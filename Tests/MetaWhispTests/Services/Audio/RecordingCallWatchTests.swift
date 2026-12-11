import XCTest
@testable import MetaWhisp

/// TASK-46 — the meeting loop's hold on the recording's call: the call apps' audio, read every tick, and one tracker
/// per recording the app started (owner D1, 2026-12-08: a recording runs until the user leaves the call; another call
/// is a new recording). A recording started by hand is the person's to end (owner, 2026-05-02).
@MainActor
final class RecordingCallWatchTests: XCTestCase {

    private let chrome = "com.google.chrome"
    private let zoom = "us.zoom.xos"
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ s: Int) -> Date { t0.addingTimeInterval(TimeInterval(s)) }

    private var watch = RecordingCallWatch(audioSupported: true)

    private func room(_ code: String) -> CallChangeTracker.Front { .room("meet:\(code)", app: chrome) }

    /// One loop tick: the audio, then the recording's call. Returns the call moved to, if any.
    @discardableResult
    private func tick(_ s: Int, _ front: CallChangeTracker.Front, generation: Int = 1,
                      input: Set<String> = [], output: Set<String> = [], readFails: Bool = false) -> String? {
        watch.hear(readFails ? nil : (input, output), at: at(s))
        return watch.observe(front: front, generation: generation, at: at(s))?.id
    }

    /// In A's room, then A is left (no mic, no sound) and B's room is joined.
    private func leaveAForB(from s: Int, generation: Int = 1) -> String? {
        for t in s...(s + 4) { XCTAssertNil(tick(t, room("aaa-aaaa-aaa"), generation: generation)) }
        var moved: String?
        for t in (s + 5)...(s + 5 + Int(CallChangeTracker.fastSeconds)) where moved == nil {
            moved = tick(t, room("bbb-bbbb-bbb"), generation: generation, input: [chrome], output: [chrome])
        }
        return moved
    }

    // MARK: - Which recording the call belongs to

    func testARecordingTheAppDidNotStartHasNoCall() {
        for s in 0...120 { XCTAssertNil(tick(s, room("bbb-bbbb-bbb"), input: [chrome], output: [chrome])) }
        XCTAssertEqual(watch.callState(generation: 1), .unknown, "a recording started by hand ends by hand")
    }

    func testAMoveToAnotherCallIsTold() {
        watch.began(generation: 1, seed: nil, at: at(0))
        for s in 0...10 { tick(s, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome]) }
        XCTAssertEqual(watch.callState(generation: 1), .live)
        XCTAssertEqual(leaveAForB(from: 11), "meet:bbb-bbbb-bbb")
    }

    func testTheCallBelongsToItsOwnRecordingOnly() {
        watch.began(generation: 1, seed: nil, at: at(0))
        for s in 0...10 { tick(s, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome]) }
        XCTAssertNil(leaveAForB(from: 11, generation: 2), "another recording is not this tracker's")
        XCTAssertEqual(watch.callState(generation: 2), .unknown)
    }

    func testARecordingStartedForAMoveKeepsTheCallItWasStartedFor() {
        watch.began(generation: 2, seed: (id: "meet:bbb-bbbb-bbb", app: chrome), at: at(0))
        // The countdown's card in front, not the call: the recording is still B's.
        tick(0, .noRoom, generation: 2, input: [chrome], output: [chrome])
        XCTAssertEqual(watch.lastCall, "meet:bbb-bbbb-bbb")
        XCTAssertEqual(watch.callState(generation: 2), .live)
        for s in 1...120 {
            XCTAssertNil(tick(s, room("bbb-bbbb-bbb"), generation: 2, input: [chrome], output: [chrome]))
        }
        XCTAssertEqual(watch.callState(generation: 2), .live)
        XCTAssertEqual(watch.lastCall, "meet:bbb-bbbb-bbb")
    }

    // MARK: - The audio

    /// A read that failed is no let-go and no move: nothing is concluded from that tick.
    func testAFailedReadConcludesNothing() {
        watch.began(generation: 1, seed: nil, at: at(0))
        for s in 0...10 { tick(s, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome]) }
        for s in 11...15 { tick(s, room("aaa-aaaa-aaa")) }
        // B since 16 s: the fast move is due at 26 s, B's tenth second.
        for s in 16...25 { XCTAssertNil(tick(s, room("bbb-bbbb-bbb"), input: [chrome], output: [chrome])) }
        XCTAssertNil(tick(26, room("bbb-bbbb-bbb"), readFails: true), "a failed read moves nothing")
        XCTAssertEqual(tick(27, room("bbb-bbbb-bbb"), input: [chrome], output: [chrome]), "meet:bbb-bbbb-bbb",
                       "the next good read does")
    }

    /// Review I46-5b — a failed read tells nothing about the call either: the end rules go by what they had before
    /// audio, not by the last good read's live or let-go.
    func testAFailedReadLeavesTheCallUnknown() {
        watch.began(generation: 1, seed: nil, at: at(0))
        for s in 0...10 { tick(s, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome]) }
        XCTAssertEqual(watch.callState(generation: 1), .live)
        tick(11, room("aaa-aaaa-aaa"), readFails: true)
        XCTAssertEqual(watch.callState(generation: 1), .unknown, "not the last read's live")
        for s in 12...20 { tick(s, room("aaa-aaaa-aaa")) }
        XCTAssertEqual(watch.callState(generation: 1), .letGo)
        tick(21, room("aaa-aaaa-aaa"), readFails: true)
        XCTAssertEqual(watch.callState(generation: 1), .unknown, "not the last read's let-go")
        tick(22, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome])
        XCTAssertEqual(watch.callState(generation: 1), .live, "the next good read tells again")
    }

    /// Before macOS 14.4 there is no audio: only a minute on the new call's page moves the recording.
    func testWithoutAudioOnlyAMinuteOnTheNewCallMoves() {
        watch = RecordingCallWatch(audioSupported: false)
        watch.began(generation: 1, seed: nil, at: at(0))
        for s in 0...10 { tick(s, room("aaa-aaaa-aaa"), readFails: true) }
        for s in 11...70 { XCTAssertNil(tick(s, room("bbb-bbbb-bbb"), readFails: true), "moved at \(s) s") }
        XCTAssertEqual(tick(71, room("bbb-bbbb-bbb"), readFails: true), "meet:bbb-bbbb-bbb")
        XCTAssertNil(watch.mic)
        XCTAssertEqual(watch.callState(generation: 1), .unknown, "no audio, the end rules stay as they were")
    }

    func testJoinedIsWhatTheAudioSays() {
        watch.hear((input: [chrome], output: []), at: at(0))
        XCTAssertEqual(watch.joined(chrome), false, "a waiting room takes the mic and plays nobody")
        watch.hear((input: [chrome], output: [chrome]), at: at(1))
        XCTAssertEqual(watch.joined(chrome), true)
        XCTAssertEqual(watch.joined(nil), false, "no call app in front")
        watch.hear(nil, at: at(2))
        XCTAssertEqual(watch.joined(chrome), false, "a failed read is not joined this tick")
        XCTAssertNil(RecordingCallWatch(audioSupported: false).joined(chrome), "no audio: the room decides")
    }

    // MARK: - After the recording

    func testTheEndedRecordingsCallIsKeptUntilTheNextRecording() {
        watch.began(generation: 1, seed: nil, at: at(0))
        tick(0, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome])
        XCTAssertEqual(watch.lastCall, "meet:aaa-aaaa-aaa", "a tab left in front is not the next event's call")
        watch.began(generation: 2, seed: nil, at: at(10))
        XCTAssertNil(watch.lastCall)
    }

    // MARK: - The call in front, for the next event's retry (independent review of I46-5c6, #2 and #3)

    /// A browser's room, or a call app's own call: the app shows no room.
    func testTheCallInFrontIsItsRoomOrItsCallAppsOwnCall() {
        tick(0, .noRoom, input: [zoom], output: [zoom])
        XCTAssertEqual(watch.frontCall(room: "meet:aaa-aaaa-aaa", app: chrome), "meet:aaa-aaaa-aaa")
        XCTAssertEqual(watch.frontCall(room: nil, app: zoom), "app:us.zoom.xos#1")
        XCTAssertNil(watch.frontCall(room: nil, app: chrome), "a page with no room")
        XCTAssertNil(watch.frontCall(room: nil, app: nil))
        // Left, then joined again: the app's next call.
        for s in 1...4 { tick(s, .noRoom) }
        tick(5, .noRoom, input: [zoom], output: [zoom])
        XCTAssertEqual(watch.frontCall(room: nil, app: zoom), "app:us.zoom.xos#2")
        // Muted: still that call.
        tick(6, .noRoom, output: [zoom])
        XCTAssertEqual(watch.frontCall(room: nil, app: zoom), "app:us.zoom.xos#2")
    }

    func testWithoutAudioACallAppsCallIsTheApp() {
        XCTAssertEqual(RecordingCallWatch(audioSupported: false).frontCall(room: nil, app: zoom), "app:us.zoom.xos")
    }

    /// The call of a recording stopped by hand is held while the user stays in it (no event's retry starts it), and
    /// let go once they leave it: their next join is a join.
    func testACallStoppedByHandIsHeldUntilItIsLeft() {
        watch.began(generation: 1, seed: nil, at: at(0))
        for s in 0...60 { tick(s, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome]) }
        watch.stoppedByHand(generation: 1, at: at(60))
        for s in 61...600 { tick(s, room("aaa-aaaa-aaa"), output: [chrome]) }
        XCTAssertTrue(watch.lastCallHeld, "still in the call the person stopped")
        for s in 601...605 { tick(s, room("aaa-aaaa-aaa")) }
        XCTAssertFalse(watch.lastCallHeld, "left: the hold is over")
    }

    /// After a stop by hand: the audio, then the held call followed, as the loop does while nothing records.
    private func follow(_ s: Int, _ front: CallChangeTracker.Front, input: Set<String> = [], output: Set<String> = []) {
        watch.hear((input, output), at: at(s))
        watch.followHeld(front: front, at: at(s))
    }

    /// Recording A in room X, stopped by hand at 60 s while the user stays in X.
    private func stopXByHand() {
        watch.began(generation: 1, seed: nil, at: at(0))
        for s in 0...60 { tick(s, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome]) }
        XCTAssertTrue(watch.stoppedByHand(generation: 1, at: at(60)))
    }

    /// Independent re-review #1 — two calls in one browser share its sound: while the stopped call is held, its
    /// browser plays no other call (that sound is the stopped call's), so B's tab glanced at does not start B on the
    /// stopped call's audio. Another app's call is its own.
    func testWhileTheStoppedCallIsHeldItsAppPlaysNoOtherCall() {
        stopXByHand()
        follow(61, room("bbb-bbbb-bbb"), input: [chrome, zoom], output: [chrome, zoom])
        XCTAssertEqual(watch.joined(chrome), false, "its sound is the stopped call's")
        XCTAssertEqual(watch.joined(zoom), true)
    }

    /// The hold's ceiling while the user never leaves: another call in front for a minute is a move to it, as during
    /// a recording (`CallChangeTracker`'s slow way); from then its browser's sound is that call's.
    func testAnotherCallInFrontForAMinuteEndsTheHold() {
        stopXByHand()
        for s in 61...120 { follow(s, room("bbb-bbbb-bbb"), input: [chrome], output: [chrome]) }
        XCTAssertTrue(watch.lastCallHeld)
        follow(121, room("bbb-bbbb-bbb"), input: [chrome], output: [chrome])
        XCTAssertFalse(watch.lastCallHeld, "moved to another call")
        XCTAssertEqual(watch.joined(chrome), true)
        XCTAssertEqual(watch.lastCall, "meet:aaa-aaaa-aaa", "the ended call stays the stopped one")
    }

    /// MiniMax re-review #3 — the user left the call (its app let go) before stopping the recording by hand: there is
    /// nothing to hold, and their next join is a join. Held from the stop, the let-go before it never counted and the
    /// call stayed held for good. A gap shorter than a let-go is no leave: the call is held.
    func testACallLeftBeforeTheStopIsNotHeld() {
        watch.began(generation: 1, seed: nil, at: at(0))
        for s in 0...60 { tick(s, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome]) }
        for s in 61...70 { tick(s, room("aaa-aaaa-aaa")) }
        XCTAssertTrue(watch.stoppedByHand(generation: 1, at: at(70)), "the call is known")
        XCTAssertFalse(watch.lastCallHeld)
        follow(71, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome])
        XCTAssertFalse(watch.lastCallHeld, "joined again")
        XCTAssertEqual(watch.joined(chrome), true)
    }

    /// The usual order: Leave, then the stop a second later. The quiet that began before the stop is the leave.
    func testALeaveJustBeforeTheStopEndsTheHoldOnceItLasts() {
        watch.began(generation: 1, seed: nil, at: at(0))
        for s in 0...60 { tick(s, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome]) }
        tick(61, room("aaa-aaaa-aaa"))
        XCTAssertTrue(watch.stoppedByHand(generation: 1, at: at(62)))
        for s in 62...66 { follow(s, room("aaa-aaaa-aaa")) }
        XCTAssertFalse(watch.lastCallHeld, "left")
    }

    /// The other bound: a leave and return during the recording is no leave from the call stopped later.
    func testALeaveEarlierInTheRecordingDoesNotEndTheHold() {
        watch.began(generation: 1, seed: nil, at: at(0))
        for s in 0...19 { tick(s, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome]) }
        for s in 20...25 { tick(s, room("aaa-aaaa-aaa")) }
        for s in 26...60 { tick(s, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome]) }
        XCTAssertTrue(watch.stoppedByHand(generation: 1, at: at(60)))
        follow(61, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome])
        XCTAssertTrue(watch.lastCallHeld)
    }

    /// Final re-review P1 — B's call has no room (Teams on the web) and is in the browser of the call stopped by hand:
    /// no tracker rule can tell it from the held call, so a minute of it in front, playing, is the person on that call
    /// (the tracker's slow rule). Until then a glance does not take the stopped call's sound for B's.
    func testACallWithoutARoomAMinuteInFrontEndsTheHold() {
        stopXByHand()
        let teams = CallChangeTracker.Front.callWithoutRoom(app: chrome)
        for s in 61...120 { follow(s, teams, input: [chrome], output: [chrome]) }
        XCTAssertTrue(watch.lastCallHeld, "under a minute")
        XCTAssertEqual(watch.joined(chrome), false)
        follow(121, teams, input: [chrome], output: [chrome])
        XCTAssertFalse(watch.lastCallHeld, "a minute on that call's page")
        XCTAssertEqual(watch.joined(chrome), true)
    }

    /// The pair: the minute is one stretch in front; back in the stopped call's tab, it starts over.
    func testTheMinuteOfACallWithoutARoomStartsOverWhenItLeavesFront() {
        stopXByHand()
        let teams = CallChangeTracker.Front.callWithoutRoom(app: chrome)
        for s in 61...100 { follow(s, teams, input: [chrome], output: [chrome]) }
        follow(101, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome])
        for s in 102...160 { follow(s, teams, input: [chrome], output: [chrome]) }
        XCTAssertTrue(watch.lastCallHeld)
    }

    /// Owner D3: a waiting room takes the mic and plays nobody — not joined, so the minute does not run.
    func testAWaitingRoomOfACallWithoutARoomKeepsTheHold() {
        stopXByHand()
        let teams = CallChangeTracker.Front.callWithoutRoom(app: chrome)
        for s in 61...200 { follow(s, teams, input: [chrome]) }
        XCTAssertTrue(watch.lastCallHeld)
    }

    /// A page that could not be read for a tick tells nothing: the minute goes on.
    func testAnUnreadPageDoesNotRestartTheMinute() {
        stopXByHand()
        let teams = CallChangeTracker.Front.callWithoutRoom(app: chrome)
        for s in 61...100 { follow(s, teams, input: [chrome], output: [chrome]) }
        follow(101, .unknown, input: [chrome], output: [chrome])
        for s in 102...121 { follow(s, teams, input: [chrome], output: [chrome]) }
        XCTAssertFalse(watch.lastCallHeld)
    }

    /// No audio read, nothing concluded: the minute does not run.
    func testAFailedReadConcludesNothingForTheHold() {
        stopXByHand()
        let teams = CallChangeTracker.Front.callWithoutRoom(app: chrome)
        for s in 61...130 { watch.hear(nil, at: at(s)); watch.followHeld(front: teams, at: at(s)) }
        XCTAssertTrue(watch.lastCallHeld)
    }

    /// Final re-review P1, the second order — the user left X, opened B's waiting room in the same browser (its mic),
    /// then stopped the recording: the recording's tracker already saw X let go, so nothing is held.
    func testALeaveTheRecordingSawBeforeTheStopHoldsNothing() {
        watch.began(generation: 1, seed: nil, at: at(0))
        for s in 0...60 { tick(s, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome]) }
        for s in 61...66 { tick(s, room("aaa-aaaa-aaa")) }
        let teams = CallChangeTracker.Front.callWithoutRoom(app: chrome)
        for s in 67...70 { tick(s, teams, input: [chrome]) }
        XCTAssertTrue(watch.stoppedByHand(generation: 1, at: at(70)), "the call is known")
        XCTAssertFalse(watch.lastCallHeld)
        follow(71, teams, input: [chrome], output: [chrome])
        XCTAssertEqual(watch.joined(chrome), true, "admitted to B")
    }

    /// Final re-review P2 1 — the held call is followed by the recording's own tracker: another room in front before
    /// the stop counts toward its minute, as it did during the recording.
    func testTheHoldKeepsTheRecordingsCountOfAnotherCallInFront() {
        watch.began(generation: 1, seed: nil, at: at(0))
        for s in 0...29 { tick(s, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome]) }
        for s in 30...59 { XCTAssertNil(tick(s, room("bbb-bbbb-bbb"), input: [chrome], output: [chrome])) }
        XCTAssertTrue(watch.stoppedByHand(generation: 1, at: at(59)))
        for s in 60...90 { follow(s, room("bbb-bbbb-bbb"), input: [chrome], output: [chrome]) }
        XCTAssertFalse(watch.lastCallHeld, "B in front for a minute since 30 s")
    }

    func testAGapShorterThanALetGoAtTheStopIsNoLeave() {
        watch.began(generation: 1, seed: nil, at: at(0))
        for s in 0...60 { tick(s, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome]) }
        tick(61, room("aaa-aaaa-aaa"))
        XCTAssertTrue(watch.stoppedByHand(generation: 1, at: at(61)))
        follow(62, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome])
        XCTAssertTrue(watch.lastCallHeld)
    }

    /// Independent re-review #2 — without audio data (below macOS 14.4) neither a leave nor a join can be told:
    /// nothing is held, and the stop refuses the event running now as before (the caller passes this answer on).
    func testWithoutAudioAStopByHandHoldsNothing() {
        var watch = RecordingCallWatch(audioSupported: false)
        watch.began(generation: 1, seed: nil, at: at(0))
        _ = watch.observe(front: room("aaa-aaaa-aaa"), generation: 1, at: at(0))
        XCTAssertEqual(watch.lastCall, "meet:aaa-aaaa-aaa")
        XCTAssertFalse(watch.stoppedByHand(generation: 1, at: at(10)))
        XCTAssertFalse(watch.lastCallHeld)
    }

    func testAStopByHandOfARecordingThatSawNoCallHoldsNothing() {
        watch.began(generation: 1, seed: nil, at: at(0))
        tick(0, .noRoom)
        XCTAssertFalse(watch.stoppedByHand(generation: 1, at: at(10)))
    }

    /// The pair: a recording ended by the app, or another recording's stop, holds nothing; the next recording starts
    /// with no hold.
    func testOnlyAStopByHandOfThatRecordingHoldsItsCall() {
        watch.began(generation: 1, seed: nil, at: at(0))
        for s in 0...60 { tick(s, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome]) }
        XCTAssertFalse(watch.lastCallHeld, "ended by the app")
        watch.stoppedByHand(generation: 2, at: at(60))
        XCTAssertFalse(watch.lastCallHeld, "another recording's stop")
        watch.stoppedByHand(generation: 1, at: at(60))
        XCTAssertTrue(watch.lastCallHeld)
        // The next recording's call, in the same browser that never let go, is not held by the last one's stop.
        watch.began(generation: 2, seed: nil, at: at(61))
        tick(61, room("bbb-bbbb-bbb"), generation: 2, input: [chrome], output: [chrome])
        XCTAssertEqual(watch.lastCall, "meet:bbb-bbbb-bbb")
        XCTAssertFalse(watch.lastCallHeld)
    }

    // MARK: - The call a meeting goes by (46.6)

    /// A move is told before the recording it ends is stopped: that stop reads the call the user left.
    func testAMoveLeavesTheLeftCallToItsStop() {
        watch.began(generation: 1, seed: nil, at: at(0))
        for s in 0...10 { tick(s, room("aaa-aaaa-aaa"), input: [chrome], output: [chrome]) }
        XCTAssertEqual(leaveAForB(from: 11), "meet:bbb-bbbb-bbb")
        XCTAssertEqual(watch.meetingCall(generation: 1), "meet:aaa-aaaa-aaa")
        XCTAssertNil(watch.meetingCall(generation: 2), "another recording's call is not this one's")
    }

    func testARecordingThatSawNoCallHasNone() {
        watch.began(generation: 1, seed: nil, at: at(0))
        tick(0, .noRoom)
        XCTAssertNil(watch.meetingCall(generation: 1))
    }

    /// A call app's count of calls tells a rejoin from a new call by the audio alone; a rejoin is one meeting.
    func testACallAppsCallGoesByTheAppForAMeeting() {
        watch.began(generation: 1, seed: (id: "app:us.zoom.xos#2", app: zoom), at: at(0))
        XCTAssertEqual(watch.meetingCall(generation: 1), "app:us.zoom.xos")
        watch.began(generation: 2, seed: (id: "meet:bbb-bbbb-bbb", app: chrome), at: at(0))
        XCTAssertEqual(watch.meetingCall(generation: 2), "meet:bbb-bbbb-bbb")
    }

    // MARK: - The name a moved-to call goes by

    func testAMovedToCallIsNamedByItsWindowOrItsApp() {
        XCTAssertEqual(RecordingCallWatch.name(of: (id: "meet:bbb-bbbb-bbb", app: chrome),
                                               frontCallName: "Google Meet", frontApp: chrome), "Google Meet")
        XCTAssertEqual(RecordingCallWatch.name(of: (id: "app:us.zoom.xos#2", app: zoom),
                                               frontCallName: nil, frontApp: "com.tinyspeck.slackmacgap"), "Zoom",
                       "a call app's call away from front goes by the app")
        XCTAssertNil(RecordingCallWatch.room(of: (id: "app:us.zoom.xos#2", app: zoom)))
        XCTAssertEqual(RecordingCallWatch.room(of: (id: "meet:bbb-bbbb-bbb", app: chrome)), "meet:bbb-bbbb-bbb")
    }
}
