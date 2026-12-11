import XCTest
@testable import MetaWhisp

/// TASK-46 46.4 — the rules a running recording answers to, once the app knows the recording's call.
/// Owner D1 (2026-12-08): the calendar never stops a recording; it runs until the user leaves the call.
/// Owner D3: when A runs past B's start, the recording stays A; B is recorded only if the user joins B.

// MARK: - The gate while a recording runs

@MainActor
final class GateWhileRecordingTests: XCTestCase {

    private let a = (id: "A@1", title: "Planning")
    private let b = (id: "B@2", title: "Feedback")

    private func evaluate(_ g: MeetingAutoStartGate, starting: (id: String, title: String)? = nil,
                          running: (id: String, title: String)?, recording: Bool,
                          call: String? = nil, eventsCall: Bool? = nil) -> MeetingAutoStartGate.Decision {
        g.evaluate(callName: call, callApp: call == nil ? nil : "com.google.Chrome", calendarEventNow: starting,
                   calendarEventInProgress: running, isRecording: recording, practiceHoldsCapture: false,
                   eventCallInFront: eventsCall)
    }

    /// B starting while A records proposes nothing: the recording stays A (D3).
    func testAnEventStartingDuringARecordingProposesNothing() {
        let g = MeetingAutoStartGate()
        XCTAssertEqual(evaluate(g, starting: b, running: b, recording: true, call: "Google Meet"), .idle)
        for _ in 0..<120 {
            XCTAssertEqual(evaluate(g, starting: b, running: b, recording: true, call: "Google Meet"), .idle)
        }
    }

    /// After A, B does not start by the clock: the user did not come to B.
    func testAnEventThatStartedDuringARecordingDoesNotStartByItselfAfterwards() {
        let g = MeetingAutoStartGate()
        _ = evaluate(g, starting: b, running: b, recording: true)
        for _ in 0..<(CalendarAutoStartRetry.cooldownTicks * 5) {
            XCTAssertEqual(evaluate(g, running: b, recording: false), .idle)
        }
    }

    /// The pair: once the user is in B's call, B starts.
    func testAnEventThatStartedDuringARecordingStartsOnceTheUserIsInItsCall() {
        let g = MeetingAutoStartGate()
        _ = evaluate(g, starting: b, running: b, recording: true)
        var last: MeetingAutoStartGate.Decision = .idle
        for _ in 0..<CalendarAutoStartRetry.cooldownTicks {
            last = evaluate(g, running: b, recording: false, call: "Google Meet", eventsCall: true)
        }
        XCTAssertEqual(last, .calendarReady(name: b.title, eventID: b.id))
    }

    /// A call in front that is not B's call (A's old tab, another room) is not B.
    func testAnotherCallInFrontIsNotTheEventsCall() {
        let g = MeetingAutoStartGate()
        _ = evaluate(g, starting: b, running: b, recording: true)
        for _ in 0..<(CalendarAutoStartRetry.cooldownTicks * 3) {
            let d = evaluate(g, running: b, recording: false, call: "Google Meet", eventsCall: false)
            if case .calendarReady = d { XCTFail("another call is not B's") }
        }
    }

    /// Nothing recording when an event starts: it starts at its time, as before (owner, 2026-05-02).
    func testAnEventStartingWithNothingRecordingStillStartsAtItsTime() {
        let g = MeetingAutoStartGate()
        XCTAssertEqual(evaluate(g, starting: a, running: a, recording: false), .calendarReady(name: a.title, eventID: a.id))
    }
}

// MARK: - A move to another call asks the gate

/// A move to another call ends the recording of the call left; the new call starts only as a call in front would
/// (review S2 #12): not a call the person stopped by hand, not a muted window already tried enough, not an event they
/// turned off.
@MainActor
final class CallChangeAsksTheGateTests: XCTestCase {

    private final class Clock { var now = Date(timeIntervalSince1970: 1_800_000_000) }

    private func tick(_ g: MeetingAutoStartGate, _ clock: Clock, call: String?, seconds: Int, recording: Bool) {
        for _ in 0..<seconds {
            clock.now += 1
            _ = g.evaluate(callName: call, callApp: call == nil ? nil : "com.google.Chrome", calendarEventNow: nil,
                           calendarEventInProgress: nil, isRecording: recording, practiceHoldsCapture: false)
        }
    }

    func testACallStoppedByHandDoesNotStartOnAMove() {
        let clock = Clock()
        let g = MeetingAutoStartGate(now: { clock.now })
        tick(g, clock, call: "Google Meet", seconds: 60, recording: true)
        g.stoppedByHand()
        tick(g, clock, call: "Zoom", seconds: 60, recording: true)
        XCTAssertFalse(g.mayStartChangedCall("Google Meet", inFront: true), "the person stopped this call")
        XCTAssertTrue(g.mayStartChangedCall("Zoom", inFront: true))
        XCTAssertTrue(g.mayStartChangedCall(nil, inFront: false), "a call with no name is no held call")
    }

    /// The pair: the hold ends once the call was out of front for its half hour.
    func testACallStoppedByHandStartsOnAMoveAfterItsRelease() {
        let clock = Clock()
        let g = MeetingAutoStartGate(now: { clock.now })
        tick(g, clock, call: "Google Meet", seconds: 60, recording: true)
        g.stoppedByHand()
        tick(g, clock, call: nil, seconds: Int(MeetingAutoStartGate.heldCallRelease), recording: true)
        XCTAssertTrue(g.mayStartChangedCall("Google Meet", inFront: true))
    }

    func testAWindowWithItsEmptyStartsSpentDoesNotStartOnAMoveToIt() {
        let clock = Clock()
        let g = MeetingAutoStartGate(now: { clock.now })
        tick(g, clock, call: "Google Meet", seconds: 1, recording: false)
        for _ in 0..<MeetingAutoStartGate.maxEmptyStarts { g.startCapturedNothing() }
        tick(g, clock, call: "Google Meet", seconds: 1, recording: true)
        XCTAssertFalse(g.mayStartChangedCall("Google Meet", inFront: true))
        XCTAssertTrue(g.mayStartChangedCall("Zoom", inFront: false), "the spent window is not the call moved to")
    }

    func testAnEventTurnedOffIsDeclined() {
        let g = MeetingAutoStartGate()
        XCTAssertFalse(g.isDeclined(eventID: "B@2"))
        g.decline(eventID: "B@2")
        XCTAssertTrue(g.isDeclined(eventID: "B@2"))
    }
}

// MARK: - Is the user in this event's call

final class EventsCallTests: XCTestCase {

    private func inCall(callInFront: Bool = true, front: String?, rooms: Set<String>, ended: String? = nil,
                        held: Bool = false, joined: Bool? = true) -> Bool {
        CalendarAutoStartRetry.inEventsCall(callInFront: callInFront, frontCall: front, eventRooms: rooms,
                                            endedCall: ended, endedCallHeld: held, joined: joined)
    }

    func testTheEventsOwnRoomInFrontIsItsCall() {
        XCTAssertTrue(inCall(front: "meet:bbb-bbbb-bbb", rooms: ["meet:bbb-bbbb-bbb", "zoom:123"]))
    }

    func testAnotherRoomIsNotTheEventsCall() {
        XCTAssertFalse(inCall(front: "meet:aaa-aaaa-aaa", rooms: ["meet:bbb-bbbb-bbb"]))
        XCTAssertFalse(inCall(front: nil, rooms: ["meet:bbb-bbbb-bbb"]), "a call with no room is not a room's call")
    }

    func testAWaitingRoomIsNotTheCallYet() {
        XCTAssertFalse(inCall(front: "meet:bbb-bbbb-bbb", rooms: ["meet:bbb-bbbb-bbb"], joined: false))
        XCTAssertTrue(inCall(front: "meet:bbb-bbbb-bbb", rooms: ["meet:bbb-bbbb-bbb"], joined: nil),
                      "without audio data the room decides")
    }

    func testForAnEventWithoutARoomTheEndedRecordingsRoomIsNotItsCall() {
        XCTAssertFalse(inCall(front: "meet:aaa-aaaa-aaa", rooms: [], ended: "meet:aaa-aaaa-aaa"))
        XCTAssertTrue(inCall(front: "meet:ccc-cccc-ccc", rooms: [], ended: "meet:aaa-aaaa-aaa"))
        XCTAssertTrue(inCall(front: nil, rooms: [], ended: "meet:aaa-aaaa-aaa"), "a call whose room is not read")
    }

    /// Independent review of I46-5c6, #3 — a meeting with a Zoom link joined in the Zoom app: the app shows no room,
    /// so its own call stands for the link's, any but the call that just ended. B was never retried there, and with
    /// the app's window in front since A ended, its window could not start it either.
    func testAnEventsMeetingJoinedInItsCallAppIsItsCall() {
        XCTAssertTrue(inCall(front: "app:us.zoom.xos#2", rooms: ["zoom:81234567890"], ended: "app:us.zoom.xos#1"))
        XCTAssertFalse(inCall(front: "app:us.zoom.xos#1", rooms: ["zoom:81234567890"], ended: "app:us.zoom.xos#1"),
                       "the call that just ended is not the next meeting's")
        XCTAssertFalse(inCall(front: "app:us.zoom.xos#2", rooms: ["meet:bbb-bbbb-bbb"], ended: "app:us.zoom.xos#1"),
                       "a Zoom call is not a Meet meeting's")
        XCTAssertTrue(inCall(front: "app:com.microsoft.teams2#1", rooms: [], ended: "meet:aaa-aaaa-aaa"),
                      "an event without a room: any call app's call")
        XCTAssertTrue(inCall(front: "app:us.zoom.xos", rooms: ["zoom:81234567890"], joined: nil),
                      "without audio data the app decides")
    }

    /// Independent review of I46-5c6, #2 — the call the person stopped by hand is no event's call while they stay in
    /// it, its room the event's or not: B is no longer refused by that stop, so this is what keeps the stopped call
    /// from starting again as B.
    func testACallStoppedByHandIsNoEventsCall() {
        XCTAssertFalse(inCall(front: "meet:rrr-rrrr-rrr", rooms: ["meet:rrr-rrrr-rrr"], ended: "meet:rrr-rrrr-rrr",
                              held: true))
        XCTAssertFalse(inCall(front: "app:us.zoom.xos#1", rooms: ["zoom:81234567890"], ended: "app:us.zoom.xos#1",
                              held: true))
        XCTAssertTrue(inCall(front: "meet:bbb-bbbb-bbb", rooms: ["meet:bbb-bbbb-bbb"], ended: "meet:rrr-rrrr-rrr",
                             held: true), "another call, joined, is not held (the stopped call's app plays no other)")
    }

    /// The loop asks the rule with the call watch's own names for the calls: the call in front (a call app's own call
    /// included), the ended one, and whether the person stopped it by hand.
    func testTheLoopAsksTheRuleWithTheWatchsCalls() throws {
        let app = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../App/AppDelegate.swift").standardized, encoding: .utf8)
        let start = try XCTUnwrap(app.range(of: "CalendarAutoStartRetry.inEventsCall(")).lowerBound
        let call = app[start...].prefix(700)
        XCTAssertTrue(call.contains("frontCall: self.callWatch.frontCall(room: frontRoom,"))
        XCTAssertTrue(call.contains("endedCall: self.callWatch.lastCall,"))
        XCTAssertTrue(call.contains("endedCallHeld: self.callWatch.lastCallHeld,"))
        XCTAssertTrue(call.contains("joined: self.callWatch.joined(frontCallApp))"))
        // A call page with no room is told as one only for a browser: a call app's own window is its own call.
        XCTAssertTrue(app.contains("?? (callName != nil && BrowserIdentity.isBrowser(bundleID)\n                        ? .callWithoutRoom(app: frontCallApp ?? bundleID.lowercased()) : .noRoom)"))
        // The held call is followed before the rule is asked, while nothing records.
        let follow = try XCTUnwrap(app.range(of: "if !self.meetingRecorder.isRecording { self.callWatch.followHeld(front: front, at: Date()) }"))
        XCTAssertLessThan(follow.lowerBound, start)
    }

    /// The pair: the same room ended by the app and joined again is the event's call (owner D3: B is recorded once
    /// the user is in it).
    func testTheEventsRoomEndedByTheAppAndJoinedAgainIsItsCall() {
        XCTAssertTrue(inCall(front: "meet:rrr-rrrr-rrr", rooms: ["meet:rrr-rrrr-rrr"], ended: "meet:rrr-rrrr-rrr"))
    }

    func testNoCallInFrontIsNoCall() {
        XCTAssertFalse(inCall(callInFront: false, front: nil, rooms: []))
        XCTAssertFalse(inCall(callInFront: false, front: "meet:bbb-bbbb-bbb", rooms: ["meet:bbb-bbbb-bbb"]))
    }
}

// MARK: - Is the recording's call still on

@MainActor
final class RecordingCallStateTests: XCTestCase {

    private let chrome = "com.google.chrome"
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private var mic = CallMicState()
    private var tracker = CallChangeTracker()

    private func tick(_ s: Int, _ front: CallChangeTracker.Front, input: Set<String> = [], output: Set<String> = []) {
        mic.observe(input: input, output: output, at: t0.addingTimeInterval(TimeInterval(s)))
        _ = tracker.observe(front: front, mic: mic, at: t0.addingTimeInterval(TimeInterval(s)))
    }

    func testNoCallSeenOrNoAudioDataIsUnknown() {
        XCTAssertEqual(tracker.callState(mic: mic), .unknown)
        tick(0, .room("meet:aaa-aaaa-aaa", app: chrome), input: [chrome], output: [chrome])
        XCTAssertEqual(tracker.callState(mic: nil), .unknown)
    }

    func testACallGoingOnIsLiveEvenWithAnotherWindowInFront() {
        tick(0, .room("meet:aaa-aaaa-aaa", app: chrome), input: [chrome], output: [chrome])
        for s in 1...600 { tick(s, .noRoom, output: [chrome]) }
        XCTAssertEqual(tracker.callState(mic: mic), .live)
    }

    func testACallThatWasLeftHasLetGo() {
        tick(0, .room("meet:aaa-aaaa-aaa", app: chrome), input: [chrome], output: [chrome])
        for s in 1...4 { tick(s, .room("meet:aaa-aaaa-aaa", app: chrome)) }
        XCTAssertEqual(tracker.callState(mic: mic), .letGo)
    }

    /// Codex review of 1.5.3 (C3): after the call was left, the same room's waiting page — the mic taken, nobody
    /// played — does not bring it back, or the recording of a call already left would run on; the rejoin below is its
    /// pair.
    func testTheSameRoomsWaitingPageDoesNotBringALeftCallBack() {
        tick(0, .room("meet:aaa-aaaa-aaa", app: chrome), input: [chrome], output: [chrome])
        for s in 1...10 { tick(s, .room("meet:aaa-aaaa-aaa", app: chrome)) }
        for s in 11...20 { tick(s, .room("meet:aaa-aaaa-aaa", app: chrome), input: [chrome]) }
        XCTAssertEqual(tracker.callState(mic: mic), .letGo)
    }

    func testRejoiningTheSameRoomIsLiveAgain() {
        tick(0, .room("meet:aaa-aaaa-aaa", app: chrome), input: [chrome], output: [chrome])
        for s in 1...10 { tick(s, .room("meet:aaa-aaaa-aaa", app: chrome)) }
        tick(11, .room("meet:aaa-aaaa-aaa", app: chrome), input: [chrome], output: [chrome])
        XCTAssertEqual(tracker.callState(mic: mic), .live)
    }
}

// MARK: - The end rules

final class EndRulesFollowTheCallTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_790_330_400)

    /// A call that let go no longer holds the recording through quiet just because its page was in front lately.
    func testACallThatLetGoNoLongerHoldsTheRecording() {
        XCTAssertFalse(MeetingEndPolicy.quietEnds(quietFor: 180, quietNeeded: 180,
                                                  lastCallSeenAt: now.addingTimeInterval(-10), now: now))
        XCTAssertTrue(MeetingEndPolicy.quietEnds(quietFor: 180, quietNeeded: 180,
                                                 lastCallSeenAt: now.addingTimeInterval(-10), now: now,
                                                 call: .letGo))
        XCTAssertFalse(MeetingEndPolicy.quietEnds(quietFor: 179, quietNeeded: 180, lastCallSeenAt: nil, now: now,
                                                  call: .letGo), "still needs the usual quiet")
        XCTAssertTrue(MeetingEndPolicy.quietEnds(quietFor: MeetingEndPolicy.quietCeilingSeconds, quietNeeded: 3600,
                                                 lastCallSeenAt: nil, now: now, call: .letGo),
                      "never later than a call nobody can tell about")
    }

    /// Review I46-3-4 #1 (owner D1: a recording runs until the user leaves the call): a call still on is not ended by
    /// quiet — not with its window out of sight, not past the quarter hour that holds a call seen on screen. What ends
    /// it: the call letting go (above), the person, the recorder's cap.
    func testALiveCallIsNotEndedByQuiet() {
        for quiet: TimeInterval in [180, MeetingEndPolicy.quietCeilingSeconds, 3 * 3600] {
            XCTAssertFalse(MeetingEndPolicy.quietEnds(quietFor: quiet, quietNeeded: 180, lastCallSeenAt: nil, now: now,
                                                      call: .live), "a live call ended after \(quiet) s of quiet")
        }
    }

    /// Without audio data, the rule stays as it was: a call seen lately holds a quarter hour.
    func testWithoutAudioDataTheQuietRuleIsAsBefore() {
        XCTAssertFalse(MeetingEndPolicy.quietEnds(quietFor: 600, quietNeeded: 180,
                                                  lastCallSeenAt: now.addingTimeInterval(-10), now: now))
        XCTAssertTrue(MeetingEndPolicy.quietEnds(quietFor: MeetingEndPolicy.quietCeilingSeconds, quietNeeded: 180,
                                                 lastCallSeenAt: now.addingTimeInterval(-10), now: now))
    }

    /// D1: the event's end never stops a call that is going on — quiet, nobody in front, every round spent.
    func testTheEventsEndNeverStopsALiveCall() {
        for attempts in [0, 1, 3, 10] {
            let d = CalendarEndStopDecision.evaluate(now: now, eventEnd: now.addingTimeInterval(-3600),
                                                     audioRMSLastNSec: 0, notifyAttemptsSoFar: attempts,
                                                     recentAudioActive: false, lastCallSeenAt: nil,
                                                     quietForSeconds: 3000, recordingCall: .live)
            guard case .silentExtend = d else { return XCTFail("a live call was \(d) at round \(attempts)") }
        }
    }

    /// The pair: once the call let go, the end check stops on quiet even with its page seen lately.
    func testTheEventsEndStopsACallThatLetGo() {
        let d = CalendarEndStopDecision.evaluate(now: now, eventEnd: now.addingTimeInterval(-120),
                                                 audioRMSLastNSec: 0, notifyAttemptsSoFar: 0,
                                                 recentAudioActive: false, lastCallSeenAt: now.addingTimeInterval(-20),
                                                 recordingCall: .letGo)
        XCTAssertEqual(d, .stopNow)
        let today = CalendarEndStopDecision.evaluate(now: now, eventEnd: now.addingTimeInterval(-120),
                                                     audioRMSLastNSec: 0, notifyAttemptsSoFar: 0,
                                                     recentAudioActive: false,
                                                     lastCallSeenAt: now.addingTimeInterval(-20))
        XCTAssertNotEqual(today, .stopNow, "without audio data, a call seen lately still holds it, as before")
    }

    func testACallChangeIsATransition() {
        XCTAssertEqual(StopOutcome.of(stopReason: "call-changed:meet:xyz-wxyz-uvw"), .transition)
    }
}

// MARK: - The meeting loop follows the call

/// The 1-second meeting loop is where the rules above meet the running app; it is read as code, as `CallWatchTests`
/// reads it.
final class TheLoopFollowsTheCallTests: XCTestCase {

    private func body(from start: String, to end: String) throws -> [String] {
        let app = try OnboardingWindowTests.codeLines(of: "App/AppDelegate.swift")
        let from = try XCTUnwrap(app.firstIndex { $0.contains(start) }, start)
        let to = try XCTUnwrap(app[from...].firstIndex { $0.contains(end) }, end)
        return Array(app[from..<to])
    }

    /// Every tick hears the call apps; while a recording runs, a move to another call ends it and starts the next,
    /// named by the meeting the screen matches. The calendar's own transition is gone.
    func testTheLoopMovesTheRecordingWithTheCall() throws {
        let loop = try body(from: "func startMeetingAutoStartTickLoop()", to: "func frontmostWindowTitle(")
        let heard = try XCTUnwrap(loop.firstIndex { $0.contains("self.callWatch.hear(CallMicHolders.read()") })
        let front = try XCTUnwrap(loop.firstIndex { $0.contains("NSWorkspace.shared.frontmostApplication") })
        XCTAssertLessThan(heard, front, "the audio is heard whatever is in front")
        XCTAssertTrue(loop.contains { $0.contains("self.callWatch.observe(front:") })
        XCTAssertTrue(loop.contains { $0.contains("eventCallInFront:") }, "the retry asks for the event's own call")
        XCTAssertFalse(loop.contains { $0.contains("BackToBackTransition") }, "the calendar moves no recording (D1)")
        let moved = try body(from: "func moveRecording(to call:", to: "func frontmostWindowTitle(")
        XCTAssertTrue(moved.contains { $0.contains("mayStartChangedCall(") }, "a move asks the gate (S2 #12)")
        let stop = try XCTUnwrap(moved.firstIndex { $0.contains("stopMeetingRecording(reason: \"call-changed:") })
        let pick = try XCTUnwrap(moved.firstIndex { $0.contains("CallMeetingMatch.pick(") })
        let start = try XCTUnwrap(moved.firstIndex { $0.contains("source: \"call-change\"") })
        XCTAssertLessThan(stop, pick)
        XCTAssertLessThan(pick, start)
    }

    /// The first minute's sniff runs on its own: the loop that started the recording goes back to watching the call at
    /// once (review S2-R2 #9), and the countdown alone holds the loop. The audio is heard through the countdown too.
    func testTheFirstMinuteDoesNotHoldTheLoop() throws {
        let start = try body(from: "private func runCountdownAndStartRecording(", to: "private func armCalendarEndStopTask(")
        let began = try XCTUnwrap(start.firstIndex { $0.contains("callWatch.began(generation:") })
        let task = try XCTUnwrap(start[began...].firstIndex { $0.contains("Task { @MainActor") })
        XCTAssertTrue(start[task...].prefix(3).contains { $0.contains("self?.sniffFirstMinute(") },
                      "the sniff is a task of its own, not awaited by the loop")
        XCTAssertFalse(start.prefix(upTo: task).contains { $0.contains("try? await Task.sleep(for: .seconds(5))") },
                       "nothing before it waits out the minute")
        let loop = try body(from: "func startMeetingAutoStartTickLoop()", to: "func frontmostWindowTitle(")
        let heard = try XCTUnwrap(loop.firstIndex { $0.contains("self.callWatch.hear(CallMicHolders.read()") })
        let held = try XCTUnwrap(loop.firstIndex { $0.contains("if self.meetingCountdownInFlight {") })
        XCTAssertLessThan(heard, held, "the call apps are heard through the countdown")
    }

    /// The recording the app starts gets its call watched from its first second; the end rules ask that call.
    func testTheRecordingsCallFeedsTheEndRules() throws {
        let start = try body(from: "private func runCountdownAndStartRecording(", to: "private func armCalendarEndStopTask(")
        let started = try XCTUnwrap(start.firstIndex { $0.contains("meetingRecorder.start(manualMode: false)") })
        let began = try XCTUnwrap(start.firstIndex { $0.contains("callWatch.began(generation:") })
        XCTAssertLessThan(started, began)
        let end = try body(from: "private func armCalendarEndStopTask(", to: "case .keepRunning:")
        XCTAssertTrue(end.contains { $0.contains("recordingCall: self.callWatch.callState(") })
        let app = try OnboardingWindowTests.codeLines(of: "App/AppDelegate.swift")
        let quiet = try XCTUnwrap(app.firstIndex { $0.contains("meetingRecorder.endsOnQuiet = {") })
        XCTAssertTrue(app[quiet...(quiet + 5)].contains { $0.contains("call: self.map { $0.callWatch.callState(") })
    }
}
