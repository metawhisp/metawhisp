import XCTest
@testable import MetaWhisp

/// TASK-46 — while a recording runs, when did the user move to another call (owner D1: another call is a new
/// recording; the same call is never cut). Two ways to confirm a move: the new call stayed 10 s and the recording's
/// call app let go of its call (fast), or the new call stayed a minute (slow, no audio evidence needed).
@MainActor
final class CallChangeTrackerTests: XCTestCase {

    private let chrome = "com.google.chrome"
    private let arc = "company.thebrowser.browser"
    private let zoom = "us.zoom.xos"
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    private var mic = CallMicState()
    private var tracker = CallChangeTracker()

    private func room(_ code: String, in app: String? = nil) -> CallChangeTracker.Front {
        .room("meet:\(code)", app: app ?? chrome)
    }

    /// One tick of the loop: the audio first, then the tracker. Returns the change, if any.
    @discardableResult
    private func tick(_ s: TimeInterval, _ front: CallChangeTracker.Front,
                      input: Set<String> = [], output: Set<String> = [], audio: Bool = true) -> String? {
        mic.observe(input: input, output: output, at: at(s))
        return tracker.observe(front: front, mic: audio ? mic : nil, at: at(s))
    }

    /// Ticks `range`, one a second; fails on any change.
    private func noChange(_ range: ClosedRange<Int>, _ front: CallChangeTracker.Front,
                          input: Set<String> = [], output: Set<String> = [], audio: Bool = true,
                          line: UInt = #line) {
        for s in range {
            XCTAssertNil(tick(TimeInterval(s), front, input: input, output: output, audio: audio),
                         "changed at \(s) s", line: line)
        }
    }

    // MARK: - One call stays one recording

    func testTheFirstCallSeenIsTheRecordingsCallNotAChange() {
        noChange(0...20, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
    }

    func testTheSameRoomNeverChangesMutedOrNot() {
        noChange(0...300, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(301...900, room("aaa-bbbb-ccc"), output: [chrome])
    }

    func testTabbingAwayAndBackKeepsTheCall() {
        noChange(0...30, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(31...400, .noRoom, input: [chrome], output: [chrome])
        noChange(401...500, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
    }

    func testAnUnreadablePageChangesNothing() {
        noChange(0...30, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(31...40, .noRoom)
        noChange(41...300, .unknown, input: [chrome], output: [chrome])
    }

    func testAnUnreadablePageDoesNotRestartTheClock() {
        noChange(0...30, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(31...60, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome])
        noChange(61...62, .unknown, input: [chrome], output: [chrome])
        noChange(63...90, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome])
        XCTAssertEqual(tick(91, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome]), "meet:xyz-wxyz-uvw")
    }

    func testACallSeenEarlierInTheRecordingNeverCountsAgain() {
        noChange(0...30, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(31...90, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome])
        XCTAssertEqual(tick(91, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome]), "meet:xyz-wxyz-uvw")
        noChange(92...400, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
    }

    func testNothingSeenYetAdoptsNothing() {
        noChange(0...5, .unknown, input: [chrome], output: [chrome])
        noChange(6...10, .noRoom)
        // The first call seen is the recording's, even this late.
        noChange(11...100, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome])
    }

    // MARK: - The first call is one the user is in (independent review of I46-5c6, #1)

    /// The browser's earlier call ended before the recording began: its app let go of it then.
    private func anEarlierCallEndedInTheBrowser() {
        mic.observe(input: [chrome], output: [chrome], at: at(-300))
        mic.observe(input: [], output: [], at: at(-200))
        mic.observe(input: [], output: [], at: at(-100))
    }

    /// A room in front that its browser does not play (the tab of a call that ended before the recording began) is
    /// not the recording's call. Taken, it read as live for good, its app having let go before it was taken: neither
    /// the quiet stop nor the calendar's end ever ran, and the recording went on to the 240-minute cap.
    func testARoomInFrontThatNobodyPlaysIsNotTheRecordingsCall() {
        anEarlierCallEndedInTheBrowser()
        noChange(0...120, room("aaa-bbbb-ccc"))
        XCTAssertNil(tracker.call)
        XCTAssertEqual(tracker.callState(mic: mic), .unknown, "the end rules stay as they were")
    }

    /// The pair: the call the user then joins is the recording's from its join, no move, and its end is told.
    func testTheCallJoinedAfterAQuietStartIsTheRecordingsCall() {
        anEarlierCallEndedInTheBrowser()
        noChange(0...30, room("aaa-bbbb-ccc"))
        noChange(31...300, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome])
        XCTAssertEqual(tracker.call?.id, "meet:xyz-wxyz-uvw")
        XCTAssertEqual(tracker.callState(mic: mic), .live)
        noChange(301...305, room("xyz-wxyz-uvw"))
        XCTAssertEqual(tracker.callState(mic: mic), .letGo)
    }

    /// A quiet room in front when a call app's call was taken is not seen: once the user leaves that call and joins
    /// the room, it is another call (owner D1), not one the recording already had.
    func testAQuietRoomAtTheStartIsANewCallOnceJoined() {
        noChange(0...30, room("aaa-bbbb-ccc"), input: [zoom], output: [zoom])
        XCTAssertEqual(tracker.call?.id, "app:us.zoom.xos#1")
        noChange(31...35, room("aaa-bbbb-ccc"))
        // In front for over ten seconds, the call app let go, and the room now plays: the fast way.
        XCTAssertEqual(tick(36, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome]), "meet:aaa-bbbb-ccc")
    }

    /// A call app's own call is taken the same way: once it plays the others, not while it only holds the mic.
    func testACallAppsWaitingRoomIsNotTheRecordingsCall() {
        noChange(0...30, .noRoom, input: [zoom])
        XCTAssertNil(tracker.call)
        noChange(31...60, .noRoom, input: [zoom], output: [zoom])
        XCTAssertEqual(tracker.call?.id, "app:us.zoom.xos#1")
    }

    // MARK: - Another call while the recording's call goes on: a minute, not ten seconds

    func testAnotherRoomInFrontWhileTheCallGoesOnIsNoChangeForAMinute() {
        // An old Meet tab, or the next meeting's waiting room opened early: the browser keeps the call's audio.
        noChange(0...30, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(31...90, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome])
    }

    func testAnotherRoomInFrontForAMinuteIsAChangeAnyway() {
        noChange(0...30, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(31...90, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome])
        XCTAssertEqual(tick(91, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome]), "meet:xyz-wxyz-uvw")
        // The new call is now the recording's: it does not change again.
        noChange(92...300, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome])
    }

    func testAMutedCallIsNotLeft() {
        // Muted: no mic, but the others still play. Only the slow way can move.
        noChange(0...30, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(31...39, room("aaa-bbbb-ccc"), output: [chrome])
        noChange(40...99, room("xyz-wxyz-uvw"), output: [chrome])
        XCTAssertEqual(tick(100, room("xyz-wxyz-uvw"), output: [chrome]), "meet:xyz-wxyz-uvw")
    }

    func testAnotherAppTakingTheMicWhileTheCallGoesOnIsAChangeOnlyAfterAMinute() {
        noChange(0...30, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(31...90, .noRoom, input: [chrome, zoom], output: [chrome, zoom])
        XCTAssertEqual(tick(91, .noRoom, input: [chrome, zoom], output: [chrome, zoom]), "app:\(zoom)#1")
    }

    func testANewRoomGlimpsedForLessThanAMinuteNeverCounts() {
        noChange(0...30, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(31...80, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome])
        noChange(81...90, .noRoom, input: [chrome], output: [chrome])
        // The clock starts again: only continuous time counts.
        noChange(91...150, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome])
        XCTAssertEqual(tick(151, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome]), "meet:xyz-wxyz-uvw")
    }

    // MARK: - The user left the call: ten seconds

    func testLeavingACallThenJoiningAnotherIsAChangeAfterTenSeconds() {
        noChange(0...100, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        // Left: the page stays on the room's address, the browser goes quiet.
        noChange(101...110, room("aaa-bbbb-ccc"))
        noChange(111...120, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome])
        XCTAssertEqual(tick(121, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome]), "meet:xyz-wxyz-uvw")
    }

    func testLeavingInOneBrowserAndJoiningInAnotherIsAChange() {
        noChange(0...100, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(101...104, .noRoom)
        noChange(105...114, room("xyz-wxyz-uvw", in: arc), input: [arc], output: [arc])
        XCTAssertEqual(tick(115, room("xyz-wxyz-uvw", in: arc), input: [arc], output: [arc]), "meet:xyz-wxyz-uvw")
    }

    func testANewRoomForNineSecondsAfterLeavingIsNoChange() {
        noChange(0...100, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(101...110, room("aaa-bbbb-ccc"))
        noChange(111...119, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome])
        noChange(120...300, .noRoom)
    }

    func testAQuietMomentEarlierInTheCallIsNoLeaving() {
        // The browser went quiet for a few seconds mid-call (a device switch), then the call went on in front:
        // that stretch is older than the call's last live moment, so it does not make an old tab a new call.
        noChange(0...30, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(31...35, room("aaa-bbbb-ccc"))
        noChange(36...60, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(61...119, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome])
    }

    // MARK: - A waiting room is not the call (owner D3: B is recorded only when the user joined it)

    func testAWaitingRoomAfterLeavingIsNoChangeUntilTheCallPlays() {
        // The waiting room takes the mic for its level meter but plays nobody yet.
        noChange(0...100, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(101...110, room("aaa-bbbb-ccc"))
        noChange(111...300, room("xyz-wxyz-uvw"), input: [chrome])
    }

    func testAWaitingRoomBecomesTheCallOnceItPlays() {
        noChange(0...100, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(101...110, room("aaa-bbbb-ccc"))
        noChange(111...300, room("xyz-wxyz-uvw"), input: [chrome])
        XCTAssertEqual(tick(301, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome]), "meet:xyz-wxyz-uvw")
    }

    func testAWaitingRoomInAnotherBrowserWhileTheCallGoesOnIsNoChangeEvenAfterAMinute() {
        noChange(0...30, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(31...200, room("xyz-wxyz-uvw", in: arc), input: [chrome, arc], output: [chrome])
    }

    func testAWaitingRoomInAnotherBrowserIsAChangeOnceItPlays() {
        noChange(0...30, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(31...200, room("xyz-wxyz-uvw", in: arc), input: [chrome, arc], output: [chrome])
        XCTAssertEqual(tick(201, room("xyz-wxyz-uvw", in: arc), input: [chrome, arc], output: [chrome, arc]),
                       "meet:xyz-wxyz-uvw")
    }

    func testMovingFromAMeetToTheZoomAppIsAChange() {
        noChange(0...100, room("aaa-bbbb-ccc"), input: [chrome], output: [chrome])
        noChange(101...110, .noRoom)
        noChange(111...120, .noRoom, input: [zoom], output: [zoom])
        XCTAssertEqual(tick(121, .noRoom, input: [zoom], output: [zoom]), "app:\(zoom)#1")
    }

    func testTheNextZoomCallIsAChange() {
        noChange(0...100, .noRoom, input: [zoom], output: [zoom])
        noChange(101...110, .noRoom)
        noChange(111...120, .noRoom, input: [zoom], output: [zoom])
        XCTAssertEqual(tick(121, .noRoom, input: [zoom], output: [zoom]), "app:\(zoom)#2")
    }

    func testAMutedZoomCallStaysOneCall() {
        noChange(0...100, .noRoom, input: [zoom], output: [zoom])
        noChange(101...400, .noRoom, output: [zoom])
        noChange(401...900, .noRoom, input: [zoom], output: [zoom])
    }

    // MARK: - Without audio data (before macOS 14.4): only the slow way

    func testWithoutAudioDataTenSecondsAfterLeavingIsNoChange() {
        noChange(0...100, room("aaa-bbbb-ccc"), audio: false)
        noChange(101...160, room("xyz-wxyz-uvw"), audio: false)
    }

    func testWithoutAudioDataAMinuteInFrontIsAChange() {
        noChange(0...100, room("aaa-bbbb-ccc"), audio: false)
        noChange(101...160, room("xyz-wxyz-uvw"), audio: false)
        XCTAssertEqual(tick(161, room("xyz-wxyz-uvw"), audio: false), "meet:xyz-wxyz-uvw")
    }

    // MARK: - A recording started by a call change

    func testASeededCallIsTheRecordingsCallFromTheStart() {
        tracker = CallChangeTracker(seed: "meet:xyz-wxyz-uvw", app: chrome, at: at(0))
        noChange(0...100, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome])
        noChange(101...110, .noRoom)
        noChange(111...120, room("ccc-dddd-eee"), input: [chrome], output: [chrome])
        XCTAssertEqual(tick(121, room("ccc-dddd-eee"), input: [chrome], output: [chrome]), "meet:ccc-dddd-eee")
    }

    func testASeededCallIsNotTakenForANewOneWhenSeenLater() {
        // The new recording starts during the countdown, before its room is in front again.
        tracker = CallChangeTracker(seed: "meet:xyz-wxyz-uvw", app: chrome, at: at(0))
        noChange(0...20, .noRoom, input: [chrome], output: [chrome])
        noChange(21...300, room("xyz-wxyz-uvw"), input: [chrome], output: [chrome])
    }
}
