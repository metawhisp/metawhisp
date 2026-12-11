import XCTest
@testable import MetaWhisp

/// When a call should start recording itself.
///
/// The gate had no tests at all, and three rules had drifted apart from the
/// behaviour anyone would expect:
///
/// 1. A call in a BROWSER had to be fullscreen. A meeting in an ordinary
///    window — the way most people run one while taking notes beside it —
///    never crossed the threshold, so recording only ever started from a
///    calendar event.
/// 2. `audioActive` was still in the signature although the caller hardcoded
///    `false` and the decision had stopped reading it (2026-05-15).
/// 3. A calendar event fired exactly once, ever. On 2026-09-17 08:30 an event
///    fired into a closed lid — ScreenCaptureKit reported no displays, the mic
///    produced nothing, and the meeting auto-stopped on silence at 08:33. When
///    the owner actually joined, nothing re-armed: the event had spent its one
///    trigger.
@MainActor
final class MeetingAutoStartGateTests: XCTestCase {

    private func gate() -> MeetingAutoStartGate { MeetingAutoStartGate() }

    private func tick(_ g: MeetingAutoStartGate, call: String?, times: Int) -> MeetingAutoStartGate.Decision {
        var last: MeetingAutoStartGate.Decision = .idle
        for _ in 0..<times {
            last = g.evaluate(callName: call, calendarEventNow: nil,
                              calendarEventInProgress: nil, isRecording: false, practiceHoldsCapture: false)
        }
        return last
    }

    // MARK: - A call in a window is still a call

    func testABrowserCallInAnOrdinaryWindowFiresAfterTenSeconds() {
        let g = gate()
        let d = tick(g, call: "Google Meet", times: 10)
        guard case .fallbackReady(let name) = d else {
            return XCTFail("a windowed call must fire, got \(d)")
        }
        XCTAssertEqual(name, "Google Meet")
    }

    func testTheStreakIsNotThereYetBeforeTenSeconds() {
        let g = gate()
        guard case .tracking(_, let left) = tick(g, call: "Google Meet", times: 9) else {
            return XCTFail("should still be tracking")
        }
        XCTAssertEqual(left, 1)
    }

    /// The native-app path keeps working — Zoom's small floating window was
    /// the 2026-05-15 report and must not regress.
    func testANativeCallAppStillFires() {
        let g = gate()
        guard case .fallbackReady = tick(g, call: "Zoom", times: 10) else {
            return XCTFail("a native call app must fire")
        }
    }

    /// Looking away resets the streak: a call window that is not in front is
    /// not evidence of anything.
    func testTheStreakResetsWhenTheCallWindowGoesAway() {
        let g = gate()
        _ = tick(g, call: "Google Meet", times: 9)
        _ = tick(g, call: nil, times: 1)
        guard case .tracking(_, let left) = tick(g, call: "Google Meet", times: 1) else {
            return XCTFail("should be tracking from the start again")
        }
        XCTAssertEqual(left, 9, "the streak starts over")
    }

    func testNoCallWindowIsIdle() {
        let g = gate()
        XCTAssertEqual(tick(g, call: nil, times: 3), .idle)
    }

    // MARK: - Calendar

    func testACalendarEventFiresImmediately() {
        let g = gate()
        let d = g.evaluate(callName: nil, calendarEventNow: (id: "E1", title: "Standup"),
                           calendarEventInProgress: nil, isRecording: false, practiceHoldsCapture: false)
        guard case .calendarReady(let name, let id) = d else {
            return XCTFail("calendar must fire at the boundary, got \(d)")
        }
        XCTAssertEqual(name, "Standup")
        XCTAssertEqual(id, "E1")
    }

    func testTheSameCalendarBoundaryDoesNotDoubleFire() {
        let g = gate()
        _ = g.evaluate(callName: nil, calendarEventNow: (id: "E1", title: "Standup"),
                       calendarEventInProgress: nil, isRecording: false, practiceHoldsCapture: false)
        let again = g.evaluate(callName: nil, calendarEventNow: (id: "E1", title: "Standup"),
                               calendarEventInProgress: nil, isRecording: false, practiceHoldsCapture: false)
        XCTAssertEqual(again, .idle, "one fire per boundary")
    }

    /// The 08:30 case: the first attempt captured nothing and the meeting is
    /// over, but the event itself is still running. It gets another chance
    /// once the person is in the call — its window in front (TASK-28, owner
    /// 2026-12-01: "if the window is not active, do not try").
    func testAnEventThatCapturedNothingGetsAnotherChance() {
        let g = gate()
        _ = g.evaluate(callName: nil, calendarEventNow: (id: "E1", title: "Standup"),
                       calendarEventInProgress: (id: "E1", title: "Standup"), isRecording: false, practiceHoldsCapture: false)
        var decision: MeetingAutoStartGate.Decision = .idle
        for _ in 0..<CalendarAutoStartRetry.cooldownTicks {
            decision = g.evaluate(callName: "Google Meet", callApp: "company.thebrowser.dia", calendarEventNow: nil,
                                  calendarEventInProgress: (id: "E1", title: "Standup"),
                                  isRecording: false, practiceHoldsCapture: false)
        }
        guard case .calendarReady(_, let id) = decision else {
            return XCTFail("a still-running event must be retried, got \(decision)")
        }
        XCTAssertEqual(id, "E1")
    }

    /// …but never while something is already recording.
    func testAnEventIsNotRetriedWhileRecording() {
        let g = gate()
        _ = g.evaluate(callName: nil, calendarEventNow: (id: "E1", title: "Standup"),
                       calendarEventInProgress: (id: "E1", title: "Standup"), isRecording: false, practiceHoldsCapture: false)
        for _ in 0..<(CalendarAutoStartRetry.cooldownTicks * 3) {
            let d = g.evaluate(callName: nil, calendarEventNow: nil,
                               calendarEventInProgress: (id: "E1", title: "Standup"),
                               isRecording: true, practiceHoldsCapture: false)
            XCTAssertEqual(d, .idle, "a running meeting must not be started again")
        }
    }
}

/// What the gate does after the person says no.
@MainActor
final class GateRespectsAManualStopTests: XCTestCase {

    private func runOut(_ g: MeetingAutoStartGate, event: (id: String, title: String),
                        ticks: Int, isRecording: Bool = false) -> MeetingAutoStartGate.Decision {
        var last: MeetingAutoStartGate.Decision = .idle
        for _ in 0..<ticks {
            last = g.evaluate(callName: nil, calendarEventNow: nil,
                              calendarEventInProgress: event, isRecording: isRecording, practiceHoldsCapture: false)
        }
        return last
    }

    /// The owner's report, 2026-09-22: stopped at 18:31:02, started itself again
    /// at 18:31:57, stopped at 18:32:23, started again at 18:33:10 — while they
    /// were not on a call.
    func testAnEventStoppedByHandNeverStartsItselfAgain() {
        let g = MeetingAutoStartGate()
        let ev = (id: "E1", title: "Weekly Sync")
        _ = g.evaluate(callName: nil, calendarEventNow: ev, calendarEventInProgress: ev, isRecording: false, practiceHoldsCapture: false)
        g.decline(eventID: ev.id)
        for _ in 0..<5 {
            XCTAssertEqual(runOut(g, event: ev, ticks: CalendarAutoStartRetry.cooldownTicks * 2), .idle,
                           "the person already said no")
        }
    }

    /// ITER-083 — every occurrence of a daily series shares one series id. Told
    /// the series, the gate carried Monday's "no" into Tuesday's meeting, and a
    /// daily with nothing else in the calendar between two days never fired
    /// again ("one fire per boundary" saw the same id).
    func testADailySeriesIsANewMeetingEachDay() {
        let start = Date(timeIntervalSince1970: 1_790_330_400)
        let monday = CalendarOccurrence(eventID: "daily", title: "Daily", start: start,
                                        end: start.addingTimeInterval(900))!.gateEvent
        let tuesday = CalendarOccurrence(eventID: "daily", title: "Daily", start: start.addingTimeInterval(86_400),
                                         end: start.addingTimeInterval(87_300))!.gateEvent
        let g = MeetingAutoStartGate()
        _ = g.evaluate(callName: nil, calendarEventNow: monday, calendarEventInProgress: monday,
                       isRecording: false, practiceHoldsCapture: false)
        g.decline(eventID: monday.id)
        let next = g.evaluate(callName: nil, calendarEventNow: tuesday, calendarEventInProgress: tuesday,
                              isRecording: false, practiceHoldsCapture: false)
        guard case .calendarReady(_, let id) = next else {
            return XCTFail("the next day's daily must start, got \(next)")
        }
        XCTAssertEqual(id, tuesday.id)
    }

    /// The cooldown is time spent NOT recording: counting through the meeting
    /// let a retry fire 98 ms after a stop (owner's log, 16:17:30).
    func testTheCooldownDoesNotRunWhileAMeetingIsRecording() {
        let g = MeetingAutoStartGate()
        let ev = (id: "E2", title: "Standup")
        _ = g.evaluate(callName: nil, calendarEventNow: ev, calendarEventInProgress: ev, isRecording: false, practiceHoldsCapture: false)
        // A long meeting runs…
        _ = runOut(g, event: ev, ticks: CalendarAutoStartRetry.cooldownTicks * 10, isRecording: true)
        // …and the first tick after it stops must not already be a retry.
        let justAfterStop = g.evaluate(callName: nil, calendarEventNow: nil,
                                       calendarEventInProgress: ev, isRecording: false, practiceHoldsCapture: false)
        XCTAssertEqual(justAfterStop, .idle, "a stop must not be followed instantly by a restart")
    }

    /// And the case the retry exists for still works: nothing recorded, nobody
    /// refused, the event is still running — and, since TASK-28 (owner
    /// 2026-12-01), the call's window is in front.
    func testAnEventNobodyRefusedIsStillRetried() {
        let g = MeetingAutoStartGate()
        let ev = (id: "E3", title: "Daily")
        _ = g.evaluate(callName: nil, calendarEventNow: ev, calendarEventInProgress: ev, isRecording: false, practiceHoldsCapture: false)
        var last: MeetingAutoStartGate.Decision = .idle
        for _ in 0..<CalendarAutoStartRetry.cooldownTicks {
            last = g.evaluate(callName: "Google Meet", callApp: "company.thebrowser.dia", calendarEventNow: nil,
                              calendarEventInProgress: ev, isRecording: false, practiceHoldsCapture: false)
        }
        guard case .calendarReady = last else {
            return XCTFail("a still-running event nobody stopped must be retried while its call is in front")
        }
    }

    /// TASK-28 — the pair: the same event with no call window in front is not
    /// tried again, however long it runs (owner: "if the window is not active, do not try").
    func testAnEventIsNotRetriedWithoutItsCallInFront() {
        let g = MeetingAutoStartGate()
        let ev = (id: "E4", title: "Performance")
        _ = g.evaluate(callName: nil, calendarEventNow: ev, calendarEventInProgress: ev, isRecording: false, practiceHoldsCapture: false)
        XCTAssertEqual(runOut(g, event: ev, ticks: CalendarAutoStartRetry.cooldownTicks * 5), .idle)
    }
}

/// A recording the person stopped by hand stays stopped until the call is over.
///
/// The owner's log, 2026-10-20: a Google Meet recording stopped by hand at
/// 19:22:52, 19:30:40 and 19:32:43 started itself again at 19:25:40, 19:31:06
/// and 19:32:56. Each time the window in front was the same call, held for ten
/// seconds: `.fallbackReady` knew nothing of the stop. The stop was kept only
/// for calendar events and on the call card's session, which the 60 s
/// session-end grace had already cleared.
@MainActor
final class GateHoldsACallStoppedByHandTests: XCTestCase {

    /// The gate's own clock: one evaluate is one second, as in the app's loop.
    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private func gate(_ clock: Clock) -> MeetingAutoStartGate {
        MeetingAutoStartGate(now: { clock.now })
    }

    @discardableResult
    private func tick(_ g: MeetingAutoStartGate, _ clock: Clock, call: String?, seconds: Int,
                      recording: Bool = false,
                      inProgress: (id: String, title: String)? = nil) -> [MeetingAutoStartGate.Decision] {
        (0..<seconds).map { _ in
            clock.now += 1
            return g.evaluate(callName: call, calendarEventNow: nil,
                              calendarEventInProgress: inProgress, isRecording: recording, practiceHoldsCapture: false)
        }
    }

    private func fired(_ decisions: [MeetingAutoStartGate.Decision]) -> Bool {
        decisions.contains { if case .fallbackReady = $0 { return true } else { return false } }
    }

    /// The call fired, recorded for a while, and the person stopped it.
    private func stoppedMeet() -> (MeetingAutoStartGate, Clock) {
        let clock = Clock()
        let g = gate(clock)
        XCTAssertTrue(fired(tick(g, clock, call: "Google Meet", seconds: 10)), "the call starts itself once")
        tick(g, clock, call: "Google Meet", seconds: 600, recording: true)
        g.stoppedByHand()
        return (g, clock)
    }

    /// 19:30:40 → 19:31:06 and 19:32:43 → 19:32:56: the call never left the front.
    func testACallStoppedByHandDoesNotStartItselfWhileItStaysInFront() {
        let (g, clock) = stoppedMeet()
        XCTAssertFalse(fired(tick(g, clock, call: "Google Meet", seconds: 20 * 60)),
                       "the person stopped this call")
        XCTAssertTrue(g.isHeld("Google Meet"))
    }

    /// 19:22:52 → 19:25:40: away from the call for two and a half minutes, then back.
    func testACallStoppedByHandDoesNotStartItselfWhenThePersonComesBackToIt() {
        let (g, clock) = stoppedMeet()
        tick(g, clock, call: nil, seconds: 160)
        XCTAssertFalse(fired(tick(g, clock, call: "Google Meet", seconds: 60)),
                       "coming back to the same call is not a new call")
    }

    /// The hold's release: half an hour with the call out of front, and the
    /// call is over — the next one in that app starts itself again.
    func testACallStoppedByHandFiresAnywayOnceItHasBeenOutOfFrontForHalfAnHour() {
        let (g, clock) = stoppedMeet()
        tick(g, clock, call: nil, seconds: Int(MeetingAutoStartGate.heldCallRelease))
        XCTAssertFalse(g.isHeld("Google Meet"))
        XCTAssertTrue(fired(tick(g, clock, call: "Google Meet", seconds: 10)),
                      "a call after the release is a new call")
    }

    /// Each sighting starts the half hour again: a long call keeps its hold.
    func testEverySightingOfTheCallStartsTheHalfHourAgain() {
        let (g, clock) = stoppedMeet()
        for _ in 0..<4 {
            tick(g, clock, call: nil, seconds: Int(MeetingAutoStartGate.heldCallRelease) - 60)
            tick(g, clock, call: "Google Meet", seconds: 5)
        }
        XCTAssertTrue(g.isHeld("Google Meet"), "the call was in front again every 29 minutes")
        XCTAssertFalse(fired(tick(g, clock, call: "Google Meet", seconds: 30)))
    }

    /// A meeting run beside the notes: the call was out of front for most of
    /// the recording, and is still the call the person stopped.
    func testACallOutOfFrontForMostOfTheRecordingIsHeldToo() {
        let clock = Clock()
        let g = gate(clock)
        XCTAssertTrue(fired(tick(g, clock, call: "Zoom", seconds: 10)))
        tick(g, clock, call: "Zoom", seconds: 30, recording: true)
        tick(g, clock, call: nil, seconds: 45 * 60, recording: true)
        g.stoppedByHand()
        XCTAssertFalse(fired(tick(g, clock, call: "Zoom", seconds: 60)),
                       "the recording was this call's")
    }

    /// A countdown dismissed with nothing recording holds the call in front —
    /// not the calls of a recording that ended long ago.
    func testADismissedCountdownDoesNotHoldTheCallsOfAnOldRecording() {
        let clock = Clock()
        let g = gate(clock)
        XCTAssertTrue(fired(tick(g, clock, call: "Zoom", seconds: 10)))
        tick(g, clock, call: "Zoom", seconds: 60, recording: true)
        tick(g, clock, call: nil, seconds: Int(MeetingAutoStartGate.heldCallRelease) + 60)
        XCTAssertTrue(fired(tick(g, clock, call: "Google Meet", seconds: 10)))
        g.stoppedByHand()
        XCTAssertTrue(g.isHeld("Google Meet"), "the countdown the person dismissed")
        XCTAssertFalse(g.isHeld("Zoom"), "that recording ended half an hour ago")
        XCTAssertFalse(fired(tick(g, clock, call: "Google Meet", seconds: 60)))
    }

    /// Another call is not the one the person stopped.
    func testAnotherCallStillStartsItselfAfterAStop() {
        let (g, clock) = stoppedMeet()
        XCTAssertTrue(fired(tick(g, clock, call: "Zoom", seconds: 10)),
                      "a different call app is a different call")
    }

    /// A call last in front long before the stop is not held by it.
    func testAStopHoldsNoCallThatWasNotInFrontLately() {
        let clock = Clock()
        let g = gate(clock)
        tick(g, clock, call: "Google Meet", seconds: 5)
        tick(g, clock, call: nil, seconds: Int(MeetingAutoStartGate.heldCallRelease) + 60)
        tick(g, clock, call: nil, seconds: 600, recording: true)
        g.stoppedByHand()
        XCTAssertFalse(g.isHeld("Google Meet"))
        XCTAssertTrue(fired(tick(g, clock, call: "Google Meet", seconds: 10)))
    }

    /// The event running at the stop is not retried either — even when the
    /// recording started from the window, not for the event.
    func testAStopByHandRefusesTheRetryOfTheEventRunningNow() {
        let clock = Clock()
        let g = gate(clock)
        let ev = (id: "E1", title: "Weekly Sync")
        _ = g.evaluate(callName: nil, calendarEventNow: ev, calendarEventInProgress: ev, isRecording: false, practiceHoldsCapture: false)
        tick(g, clock, call: "Google Meet", seconds: 600, recording: true, inProgress: ev)
        g.stoppedByHand()
        let after = tick(g, clock, call: nil, seconds: CalendarAutoStartRetry.cooldownTicks * 5, inProgress: ev)
        XCTAssertFalse(after.contains { if case .calendarReady = $0 { return true } else { return false } },
                       "the person stopped the meeting this event is")
    }

    /// Another call's recording runs while event B starts (owner D3: B starts only once its own call is joined); the
    /// person stops that recording by hand. Returns B.
    private func handStopOfACallWhileBStarted(_ g: MeetingAutoStartGate, _ clock: Clock,
                                              callKnown: Bool) -> (id: String, title: String) {
        tick(g, clock, call: "Google Meet", seconds: 600, recording: true)
        let b = (id: "B", title: "Retro")
        clock.now += 1
        _ = g.evaluate(callName: "Google Meet", calendarEventNow: b, calendarEventInProgress: b, isRecording: true,
                       practiceHoldsCapture: false)
        tick(g, clock, call: "Google Meet", seconds: 300, recording: true, inProgress: b)
        g.stoppedByHand(callKnown: callKnown)
        return b
    }

    private func retried(_ g: MeetingAutoStartGate, _ clock: Clock, _ ev: (id: String, title: String)) -> Bool {
        (0...CalendarAutoStartRetry.cooldownTicks).contains { _ in
            clock.now += 1
            return g.evaluate(callName: "Google Meet", calendarEventNow: nil, calendarEventInProgress: ev,
                              isRecording: false, practiceHoldsCapture: false, eventCallInFront: true)
                == .calendarReady(name: ev.title, eventID: ev.id)
        }
    }

    /// Independent review of I46-5c6, #2 — stopping that recording is about its own call, not B: B is not refused,
    /// and once the person is in B's call its retry fires. The stopped call itself is kept from being taken for B's by
    /// the call watch (`RecordingCallWatch.lastCallHeld`).
    func testAStopByHandOfAnotherCallDoesNotRefuseAnEventThatStartedDuringIt() {
        let clock = Clock()
        let g = gate(clock)
        let b = handStopOfACallWhileBStarted(g, clock, callKnown: true)
        XCTAssertFalse(g.isDeclined(eventID: b.id))
        XCTAssertTrue(retried(g, clock, b), "the person joined B")
    }

    /// The pair: with the stopped recording's call not known (started by hand, or no call seen), nothing tells B's call
    /// from the one stopped, so B is refused as before.
    func testAStopByHandOfAnUnknownCallRefusesTheEventRunningNow() {
        let clock = Clock()
        let g = gate(clock)
        let b = handStopOfACallWhileBStarted(g, clock, callKnown: false)
        XCTAssertTrue(g.isDeclined(eventID: b.id))
        XCTAssertFalse(retried(g, clock, b))
    }

    /// Independent re-review #3 — a known call's stop (held, or already left) refuses no event running now, whenever
    /// it started: the event whose meeting the recording was is refused by its occurrence (the app's stop), and the
    /// call watch keeps a held call from being any event's. Refusing it here left B unrecorded after an unrelated call
    /// was stopped.
    /// The event here began before this recording, which is another call's (the recording's own event is refused by
    /// its occurrence at the app's stop, not by the gate: final re-review P2 2).
    func testAStopByHandOfAKnownCallRefusesNoEventRunningNow() {
        let clock = Clock()
        let g = gate(clock)
        let ev = (id: "E2", title: "Planning")
        tick(g, clock, call: "Google Meet", seconds: 600, recording: true, inProgress: ev)
        g.stoppedByHand(callKnown: true)
        XCTAssertFalse(g.isDeclined(eventID: ev.id))
        XCTAssertTrue(retried(g, clock, ev), "the person joined the event's own call")
    }

    /// The next event's start is a new meeting, held call or not.
    func testTheNextEventStillStartsAfterAStop() {
        let (g, clock) = stoppedMeet()
        clock.now += 1
        let d = g.evaluate(callName: "Google Meet", calendarEventNow: (id: "E2", title: "Retro"),
                           calendarEventInProgress: (id: "E2", title: "Retro"), isRecording: false, practiceHoldsCapture: false)
        guard case .calendarReady(_, let id) = d else {
            return XCTFail("a new event must start, got \(d)")
        }
        XCTAssertEqual(id, "E2")
    }
}

/// The app tells the gate of every stop by hand, and the call card asks the
/// gate before announcing a call that would not start.
final class ManualStopReachesTheGateTests: XCTestCase {

    private func appDelegate() throws -> String {
        try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../App/AppDelegate.swift").standardized, encoding: .utf8)
    }

    private func body(of marker: String, in source: String, length: Int) throws -> Substring {
        let start = try XCTUnwrap(source.range(of: marker), "\(marker) is gone").lowerBound
        return source[start...].prefix(length)
    }

    func testAStopByHandHoldsTheCall() throws {
        let stop = try body(of: "private func stopMeetingRecording(reason: String)", in: appDelegate(), length: 2600)
        XCTAssertTrue(stop.contains("let outcome = StopOutcome.of(stopReason: reason)"))
        XCTAssertTrue(stop.contains("if outcome == .refusal {\n            let callKnown = callWatch.stoppedByHand(generation: meetingRecorder.recordingGeneration, at: Date())\n            MeetingAutoStartGate.shared.stoppedByHand(callKnown: callKnown)"),
                      "only a stop by hand holds the call, and every one does")
        // The outcome itself: every hand stop is a refusal (`StopOutcomeTests`).
        XCTAssertEqual(StopOutcome.of(stopReason: "card-tap-stop"), .refusal)
    }

    func testADismissedCountdownHoldsTheCall() throws {
        let cancelled = try body(of: "countdown cancelled by user", in: appDelegate(), length: 500)
        XCTAssertTrue(cancelled.contains("MeetingAutoStartGate.shared.stoppedByHand()"))
    }

    func testTheCallCardIsNotShownForAHeldCall() throws {
        let detect = try body(of: "private func handleCallContext(_ callName: String?)", in: appDelegate(), length: 2400)
        XCTAssertTrue(detect.contains("MeetingAutoStartGate.shared.isHeld(callName)"))
    }
}

/// Step-1 review #6 — the onboarding practice holds the microphone, so every
/// meeting start is refused. Those refusals used to spend an event's three
/// attempts, and the event never started after the practice. Now nothing is
/// proposed while the practice holds it, a refusal that still happens (the
/// practice took the microphone during a countdown) is given back, and the
/// same running event starts once the practice ends.
@MainActor
final class GateWaitsForThePracticeTests: XCTestCase {
    private let event = (id: "E1", title: "Standup")

    /// The event's call window, in front. TASK-28 (owner, 2026-12-01): after an attempt that ran, the event is tried
    /// again only while its call window is in front.
    private let call = "Google Meet"

    private func tick(_ g: MeetingAutoStartGate, now: (id: String, title: String)? = nil,
                      held: Bool, inFront: String? = nil) -> MeetingAutoStartGate.Decision {
        g.evaluate(callName: inFront, calendarEventNow: now, calendarEventInProgress: event,
                   isRecording: false, practiceHoldsCapture: held)
    }

    /// Ticks until the gate proposes the event; nil when it never does.
    private func ticksUntilProposed(_ g: MeetingAutoStartGate, within limit: Int, inFront: String? = nil) -> Int? {
        for n in 1...limit {
            if case .calendarReady(_, let id) = tick(g, held: false, inFront: inFront), id == event.id { return n }
        }
        return nil
    }

    func testAnEventThatStartsDuringThePracticeStartsOnceItEnds() {
        let g = MeetingAutoStartGate()
        // The event begins while the practice holds the microphone and keeps
        // running past all three attempts' worth of ticks.
        for n in 0..<(CalendarAutoStartRetry.maxAttempts * CalendarAutoStartRetry.cooldownTicks + 5) {
            XCTAssertEqual(tick(g, now: n < 65 ? event : nil, held: true), .idle, "tick \(n): nothing is proposed")
        }
        // The practice ends: the same running event is proposed at once.
        XCTAssertEqual(ticksUntilProposed(g, within: 1), 1)
    }

    /// Codex's case: the third attempt is refused because the practice took
    /// the microphone during its countdown; the practice ends; the same
    /// ongoing event starts.
    func testAThirdAttemptRefusedByThePracticeIsGivenBack() {
        let g = MeetingAutoStartGate()
        guard case .calendarReady = tick(g, now: event, held: false) else { return XCTFail("attempt 1, the boundary") }
        // Attempts 1 and 2 ran and recorded nothing: they count. The call window stays in front, so each is tried again.
        XCTAssertEqual(ticksUntilProposed(g, within: CalendarAutoStartRetry.cooldownTicks, inFront: call),
                       CalendarAutoStartRetry.cooldownTicks, "attempt 2")
        XCTAssertEqual(ticksUntilProposed(g, within: CalendarAutoStartRetry.cooldownTicks, inFront: call),
                       CalendarAutoStartRetry.cooldownTicks, "attempt 3")
        g.refund(eventID: event.id)          // its countdown ended refused: the practice had the microphone
        for n in 0..<(3 * CalendarAutoStartRetry.cooldownTicks) {
            XCTAssertEqual(tick(g, held: true, inFront: call), .idle, "tick \(n): the practice still has the microphone")
        }
        XCTAssertEqual(ticksUntilProposed(g, within: 1, inFront: call), 1, "the practice ended: the same event starts")
    }

    /// The owner's rule beside it: with the call window not in front, the attempt given back is not made either.
    func testAnAttemptGivenBackWaitsForTheCallWindow() {
        let g = MeetingAutoStartGate()
        _ = tick(g, now: event, held: false)
        _ = ticksUntilProposed(g, within: CalendarAutoStartRetry.cooldownTicks, inFront: call)
        _ = ticksUntilProposed(g, within: CalendarAutoStartRetry.cooldownTicks, inFront: call)
        g.refund(eventID: event.id)
        XCTAssertNil(ticksUntilProposed(g, within: 2 * CalendarAutoStartRetry.cooldownTicks), "no call window in front")
        XCTAssertEqual(ticksUntilProposed(g, within: 1, inFront: call), 1, "the window is in front again")
    }

    /// The ceiling still holds for attempts that ran: a refund gives back
    /// only the refused one.
    func testAttemptsThatRanStillReachTheCeiling() {
        let g = MeetingAutoStartGate()
        _ = tick(g, now: event, held: false)
        XCTAssertNotNil(ticksUntilProposed(g, within: CalendarAutoStartRetry.cooldownTicks, inFront: call), "attempt 2")
        XCTAssertNotNil(ticksUntilProposed(g, within: CalendarAutoStartRetry.cooldownTicks, inFront: call), "attempt 3")
        XCTAssertNil(ticksUntilProposed(g, within: 5 * CalendarAutoStartRetry.cooldownTicks, inFront: call), "three attempts ran")
        g.refund(eventID: "an event never proposed")
        XCTAssertNil(ticksUntilProposed(g, within: 2 * CalendarAutoStartRetry.cooldownTicks, inFront: call))
    }
}

/// ITER-083 I2 — what may start after the app itself ended a recording.
/// A person's stop holds the call for 30 minutes out of front; the app's own
/// end holds only the window still in front, so an abandoned tab does not
/// record itself again, and the next call in the same app still starts.
@MainActor
final class GateAfterTheAppEndsARecordingTests: XCTestCase {

    private func ticks(_ g: MeetingAutoStartGate, call: String?, app: String? = "app.dia", _ n: Int,
                       recording: Bool = false,
                       running: (id: String, title: String)? = nil) -> MeetingAutoStartGate.Decision {
        var last: MeetingAutoStartGate.Decision = .idle
        for _ in 0..<n {
            last = g.evaluate(callName: call, callApp: call == nil ? nil : app, calendarEventNow: nil,
                              calendarEventInProgress: running, isRecording: recording, practiceHoldsCapture: false)
        }
        return last
    }

    /// Whether any of `n` ticks proposes a start from the window.
    private func fires(_ g: MeetingAutoStartGate, call: String, app: String = "app.dia", within n: Int) -> Bool {
        (0..<n).contains { _ in
            if case .fallbackReady = g.evaluate(callName: call, callApp: app, calendarEventNow: nil,
                                               calendarEventInProgress: nil, isRecording: false,
                                               practiceHoldsCapture: false) { return true }
            return false
        }
    }

    func testTheWindowLeftInFrontStartsNothing() {
        let g = MeetingAutoStartGate()
        _ = ticks(g, call: "Google Meet", 5, recording: true)
        g.endedByApp()
        XCTAssertFalse(fires(g, call: "Google Meet", within: 60), "the tab left open after the call")
    }

    /// The pair: released the moment it leaves front.
    func testTheWindowStartsAgainOnceItHasLeftFront() {
        let g = MeetingAutoStartGate()
        _ = ticks(g, call: "Google Meet", 5, recording: true)
        g.endedByApp()
        _ = ticks(g, call: nil, 1)
        XCTAssertTrue(fires(g, call: "Google Meet", within: 10), "the next call in the same app must start")
    }

    /// Codex, I2 review — "Google Meet" names every Meet window. The hold is
    /// on the window that stayed in front, not the name: a Meet in another
    /// browser, switched to directly, starts.
    func testAnotherAppsCallOfTheSameNameStillStarts() {
        let g = MeetingAutoStartGate()
        _ = ticks(g, call: "Google Meet", app: "app.dia", 5, recording: true)
        g.endedByApp()
        XCTAssertTrue(fires(g, call: "Google Meet", app: "com.google.Chrome", within: 10),
                      "a different window with the same call name must start")
    }

    /// The retry is for a start that captured nothing. A meeting that was
    /// saved is over for its occurrence: on 2026-11-06 12:28 a correct silence
    /// stop was followed by a retry 68 s later, which the owner stopped by hand.
    func testASavedMeetingIsNotRetried() {
        let g = MeetingAutoStartGate()
        let ev = (id: "E@1", title: "Weekly")
        _ = g.evaluate(callName: nil, calendarEventNow: ev, calendarEventInProgress: ev,
                       isRecording: false, practiceHoldsCapture: false)
        _ = ticks(g, call: nil, 30, recording: true, running: ev)
        g.recordingSaved(eventID: ev.id)
        for tick in 0..<(CalendarAutoStartRetry.cooldownTicks * 3) {
            let d = g.evaluate(callName: nil, calendarEventNow: nil, calendarEventInProgress: ev,
                               isRecording: false, practiceHoldsCapture: false)
            XCTAssertEqual(d, .idle, "tick \(tick): a recorded occurrence is not started again")
        }
    }

    /// A muted call in front: the first minute was silent, the start was
    /// thrown away, and the window starts it again — at most three times while
    /// it stays in front.
    func testAMutedCallInFrontIsTriedAtMostThreeTimes() {
        let g = MeetingAutoStartGate()
        _ = ticks(g, call: "Zoom", 1, recording: true)
        for _ in 0..<MeetingAutoStartGate.maxEmptyStarts { g.startCapturedNothing() }
        XCTAssertFalse(fires(g, call: "Zoom", within: 60))
    }

    /// The pair: below the bound it still starts, and leaving front starts the count over.
    func testAMutedCallStartsAgainBelowTheBoundOrAfterLeavingFront() {
        let g = MeetingAutoStartGate()
        _ = ticks(g, call: "Zoom", 1, recording: true)
        g.startCapturedNothing()
        g.startCapturedNothing()
        XCTAssertTrue(fires(g, call: "Zoom", within: 10), "two empty starts: try again")
        g.startCapturedNothing()
        _ = ticks(g, call: nil, 1)
        XCTAssertTrue(fires(g, call: "Zoom", within: 10), "out of front starts over")
    }

    /// Codex, I2 review — a calendar start's empty minute counts against the
    /// call in front too, and the calendar retry respects the same bound: one
    /// muted call in front gets three tries in all, not three per path.
    func testTheCalendarRetryCountsTheSameEmptyStarts() {
        let g = MeetingAutoStartGate()
        let ev = (id: "E@1", title: "Weekly")
        _ = g.evaluate(callName: "Zoom", callApp: "us.zoom", calendarEventNow: ev, calendarEventInProgress: ev,
                       isRecording: false, practiceHoldsCapture: false)
        _ = ticks(g, call: "Zoom", app: "us.zoom", 1, recording: true, running: ev)
        for _ in 0..<MeetingAutoStartGate.maxEmptyStarts { g.startCapturedNothing() }
        for tick in 0..<(CalendarAutoStartRetry.cooldownTicks * 2) {
            let d = g.evaluate(callName: "Zoom", callApp: "us.zoom", calendarEventNow: nil, calendarEventInProgress: ev,
                               isRecording: false, practiceHoldsCapture: false)
            XCTAssertEqual(d, .idle, "tick \(tick)")
        }
    }
}

/// Codex review of TASK-28, round 2: a tick whose call window could not be read — the page's address unknown and
/// the title naming no call — is not "the call left front". It changes nothing: the stop protection holds and the
/// window streak neither grows nor starts over.
@MainActor
final class UnknownCallObservationTests: XCTestCase {

    private func tick(_ g: MeetingAutoStartGate, _ call: String?, observed: Bool = true) -> MeetingAutoStartGate.Decision {
        g.evaluate(callName: call, callApp: call == nil ? nil : "company.thebrowser.dia", calendarEventNow: nil,
                   calendarEventInProgress: nil, isRecording: false, practiceHoldsCapture: false, callObserved: observed)
    }

    func testAnUnknownTickKeepsTheProtectionAfterTheAppEndedTheRecording() {
        let g = MeetingAutoStartGate()
        _ = tick(g, "Google Meet")
        g.endedByApp()
        for _ in 0..<5 { XCTAssertEqual(tick(g, nil, observed: false), .idle) }
        for n in 0..<30 {
            XCTAssertEqual(tick(g, "Google Meet"), .idle, "tick \(n): the ended call never left front")
        }
    }

    /// The pair: a tick that saw no call does let the window go, and the call then starts on its own.
    func testAConfirmedAbsenceStillReleasesTheProtection() {
        let g = MeetingAutoStartGate()
        _ = tick(g, "Google Meet")
        g.endedByApp()
        _ = tick(g, nil)
        let fired = (0..<15).contains { _ in
            if case .fallbackReady = tick(g, "Google Meet") { return true } else { return false }
        }
        XCTAssertTrue(fired)
    }

    /// Leaving the call for another tab while one read is unknown: the unknown tick does not complete the streak,
    /// and the next tick, which sees no call, starts it over.
    func testAnUnknownTickNeitherCompletesNorResetsTheStreak() {
        let g = MeetingAutoStartGate()
        for _ in 0..<(MeetingAutoStartGate.sustainedSecondsRequired - 1) { _ = tick(g, "Google Meet") }
        XCTAssertEqual(tick(g, nil, observed: false), .idle)
        guard case .fallbackReady = tick(g, "Google Meet") else {
            return XCTFail("the streak resumes where it was")
        }
        for _ in 0..<(MeetingAutoStartGate.sustainedSecondsRequired - 1) { _ = tick(g, "Google Meet") }
        XCTAssertEqual(tick(g, nil, observed: false), .idle)
        XCTAssertEqual(tick(g, nil), .idle)
        XCTAssertNotEqual(tick(g, "Google Meet"), .fallbackReady(name: "Google Meet"), "a seen absence starts it over")
    }
}

