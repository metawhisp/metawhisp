import AppKit
import Combine
import XCTest
@testable import MetaWhisp

/// TASK-59 — a calendar meeting started while the displays slept.
/// ScreenCaptureKit answered "0 displays", so the meeting went on with the
/// microphone alone and asked for system audio five times, ten seconds apart.
/// Two minutes in the displays were back, but nothing asked again: two hours
/// were saved without the other side.
///
/// The chase had a ceiling and no release. It now lasts as long as the
/// meeting does, at a pace that cannot spin, and ends with the meeting. A
/// channel that joins late lands where it belongs on the meeting's timeline.
@MainActor
final class SystemAudioRejoinTests: XCTestCase {

    /// The bug: a display that comes back two hours in is joined.
    func testAMeetingThatStartedWithNoDisplayJoinsWhenADisplayComesBackHoursLater() async {
        let meeting = JoinHarness()
        meeting.beginWithoutTheOtherSide()
        await meeting.run(to: 7200)
        XCTAssertTrue(meeting.recorder.systemAudioDown, "no display yet: the meeting is on the microphone")
        XCTAssertFalse(meeting.system.isRecording)

        meeting.displayAwake = true
        await meeting.run(to: 7200 + MeetingStartPolicy.slowSystemJoinDelaySeconds + 2)
        XCTAssertTrue(meeting.system.isRecording, "the display is back: the other side joins")
        XCTAssertFalse(meeting.recorder.systemAudioDown)
        XCTAssertTrue(meeting.tickerCancelled, "joined: nothing ticks for the join any more")
        XCTAssertTrue(meeting.recorder.isRecording)
        _ = meeting.recorder.stop()
    }

    /// Its pair: no display ever. The meeting stays on the microphone and is
    /// asked about at a pace that cannot spin — five tries ten seconds apart,
    /// then one every thirty seconds for as long as it runs.
    func testWithNoDisplayEverTheMeetingStaysOnTheMicAndIsAskedEveryThirtySeconds() async {
        let meeting = JoinHarness()
        meeting.beginWithoutTheOtherSide()
        await meeting.run(to: 3600)

        XCTAssertTrue(meeting.recorder.isRecording)
        XCTAssertTrue(meeting.recorder.systemAudioDown)
        XCTAssertFalse(meeting.system.isRecording)
        XCTAssertFalse(meeting.tickerCancelled, "an hour in, it is still being asked for")

        let attempts = meeting.attemptsAt
        let fast = MeetingStartPolicy.fastSystemJoinAttempts
        XCTAssertGreaterThan(attempts.count, fast + 100, "asked for all hour, not five times")
        XCTAssertLessThanOrEqual(attempts.count, fast + Int(3600 / MeetingStartPolicy.slowSystemJoinDelaySeconds),
                                 "a chase that cannot spin")
        let gaps = zip(attempts.dropFirst(), attempts).map { $0 - $1 }
        for gap in gaps.prefix(fast - 1) {
            XCTAssertGreaterThanOrEqual(gap, MeetingStartPolicy.systemJoinDelaySeconds)
            XCTAssertLessThan(gap, MeetingStartPolicy.slowSystemJoinDelaySeconds)
        }
        for gap in gaps.dropFirst(fast - 1) {
            XCTAssertGreaterThanOrEqual(gap, MeetingStartPolicy.slowSystemJoinDelaySeconds)
            XCTAssertLessThanOrEqual(gap, MeetingStartPolicy.slowSystemJoinDelaySeconds + 2)
        }
        _ = meeting.recorder.stop()
    }

    /// The chase ends with the meeting: its ticker is cancelled, and a
    /// display that comes back afterwards brings nothing up.
    func testStoppingTheMeetingEndsTheChase() async {
        let meeting = JoinHarness()
        meeting.beginWithoutTheOtherSide()
        await meeting.run(to: 120)
        let asked = meeting.attemptsAt.count

        _ = meeting.recorder.stop()
        XCTAssertTrue(meeting.tickerCancelled, "no timer outlives the meeting")

        meeting.displayAwake = true
        await meeting.run(to: 600)
        XCTAssertEqual(meeting.attemptsAt.count, asked, "nothing is asked after the meeting stopped")
        XCTAssertFalse(meeting.system.isRecording)
    }

    /// An attempt still being set up when the meeting stops does not bring
    /// the channel up when its setup finally answers.
    func testAnAttemptInFlightWhenTheMeetingStopsBringsNothingUp() async {
        let meeting = JoinHarness()
        let setup = Gate()
        meeting.system.openStream = { [unowned meeting] _, attempt in   // a display, slow to answer
            await setup.wait()
            return meeting.opened(attempt)
        }
        meeting.beginWithoutTheOtherSide()
        await meeting.run(to: MeetingStartPolicy.systemJoinDelaySeconds)
        XCTAssertTrue(meeting.system.isStarting, "an attempt is in flight")

        _ = meeting.recorder.stop()
        setup.open()
        await meeting.drain()
        XCTAssertFalse(meeting.system.isRecording, "a stopped meeting's attempt must not record")
        XCTAssertFalse(meeting.system.isStarting)
    }

    /// The joined channel lands on the meeting's timeline: the recorder hands
    /// the capture the meeting's own start, and the first buffer sits at the
    /// second it was heard — not at the second the attempt was made.
    func testAJoinedChannelLandsOnTheMeetingsTimeline() async {
        let meeting = JoinHarness()
        meeting.beginWithoutTheOtherSide()
        await meeting.run(to: 15)
        meeting.displayAwake = true
        await meeting.run(to: 25)
        XCTAssertTrue(meeting.system.isRecording, "the attempt made 21 s in brought it up")

        // Its first buffer was heard 0.4 s after that attempt.
        meeting.system.deliver([0.5], capturedAt: meeting.start + .seconds(21.4), attempt: meeting.system.captureSession)
        let micIndex = MicRecovery.expectedSamples(elapsed: 21.4, sampleRate: MeetingRecorder.micSampleRate)
        XCTAssertEqual(meeting.system.placedLeadingSilence, micIndex)
        XCTAssertEqual(meeting.system.peekSamples(from: micIndex, count: 1), [0.5])
        _ = meeting.recorder.stop()
    }
}

/// The displays waking is when a display comes back: a meeting still without
/// the other side asks for it at once, not at its next attempt up to thirty
/// seconds later (TASK-59: 0 displays at 08:30, displays back at 08:32:09).
@MainActor
final class SystemAudioWakeTests: XCTestCase {

    func testDisplaysWakingAskForTheOtherSideAtOnce() async {
        let meeting = JoinHarness()
        meeting.beginWithoutTheOtherSide()
        await meeting.run(to: 100)                    // the slow pace: asked at 85, next not before 116
        let asked = meeting.attemptsAt.count

        meeting.displayAwake = true
        meeting.signals.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await meeting.until { meeting.attemptsAt.count > asked }
        await meeting.settle()
        XCTAssertEqual(meeting.attemptsAt.count, asked + 1)
        XCTAssertEqual(meeting.attemptsAt.last, 100, "asked the second the displays woke")
        XCTAssertTrue(meeting.system.isRecording)

        await meeting.run(to: 101)
        XCTAssertFalse(meeting.recorder.systemAudioDown)
        _ = meeting.recorder.stop()
    }

    /// The Mac waking and the screen unlocking say the same.
    func testTheMacWakingAndTheScreenUnlockingAskToo() async {
        for name in [NSWorkspace.didWakeNotification, Notification.Name("com.apple.screenIsUnlocked")] {
            let meeting = JoinHarness()
            meeting.beginWithoutTheOtherSide()
            await meeting.run(to: 100)
            let asked = meeting.attemptsAt.count
            meeting.signals.post(name: name, object: nil)
            await meeting.until { meeting.attemptsAt.count > asked }
            XCTAssertEqual(meeting.attemptsAt.count, asked + 1, "\(name.rawValue) asks at once")
            _ = meeting.recorder.stop()
        }
    }

    /// The pair: a wake cannot make the chase spin. A burst of signals while
    /// no display is there asks at most twice — once at once, once right
    /// after that attempt — and the pace goes on as before.
    func testABurstOfWakeSignalsAsksAtMostTwice() async {
        let meeting = JoinHarness()
        meeting.beginWithoutTheOtherSide()
        await meeting.run(to: 100)
        let asked = meeting.attemptsAt.count
        for _ in 0..<5 {
            meeting.signals.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
            meeting.signals.post(name: NSWorkspace.didWakeNotification, object: nil)
        }
        await meeting.until { meeting.attemptsAt.count > asked }
        await meeting.settle()
        await meeting.run(to: 125)
        XCTAssertEqual(meeting.attemptsAt.count, asked + 2)
        XCTAssertFalse(meeting.system.isRecording)
        _ = meeting.recorder.stop()
    }

    /// Nothing to ask for: no meeting, or one that already has the other side.
    func testAWakeWithoutAMeetingMissingTheOtherSideAsksNothing() async {
        let idle = JoinHarness()
        idle.signals.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await idle.drain()
        XCTAssertTrue(idle.attemptsAt.isEmpty, "no meeting")

        let joined = JoinHarness()
        joined.displayAwake = true
        joined.beginWithoutTheOtherSide()
        await joined.run(to: 12)
        XCTAssertTrue(joined.system.isRecording)
        let asked = joined.attemptsAt.count
        joined.signals.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await joined.drain()
        XCTAssertEqual(joined.attemptsAt.count, asked, "the other side is already there")
        _ = joined.recorder.stop()

        let stopped = JoinHarness()
        stopped.beginWithoutTheOtherSide()
        await stopped.run(to: 30)
        _ = stopped.recorder.stop()
        stopped.displayAwake = true
        let before = stopped.attemptsAt.count
        stopped.signals.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await stopped.drain()
        XCTAssertEqual(stopped.attemptsAt.count, before, "the meeting is over")
    }

    /// What the app listens for.
    func testTheAppListensForTheDisplaysTheMacAndTheScreenUnlock() {
        let names = MeetingRecorder.displaySignals.map(\.name)
        XCTAssertTrue(names.contains(NSWorkspace.screensDidWakeNotification))
        XCTAssertTrue(names.contains(NSWorkspace.didWakeNotification))
        XCTAssertTrue(names.contains(Notification.Name("com.apple.screenIsUnlocked")))
    }
}

/// A meeting that `start()` left on the microphone, with the system channel's
/// display, the clock and the ticker in the test's hands — no microphone, no
/// screen capture, no timer.
@MainActor
final class JoinHarness {
    let system = SystemAudioCaptureService()
    let recorder: MeetingRecorder
    /// The meeting's timeline began here.
    let start = SuspendingClock.now
    /// Seconds into the meeting, as the test runs it.
    private(set) var second: Double = 0
    var displayAwake = false
    /// The seconds at which the system channel was asked for.
    private(set) var attemptsAt: [Double] = []
    private(set) var tickerCancelled = false
    /// Where this meeting hears the displays, the Mac or the screen wake.
    let signals: CountingCenter

    init() {
        let signals = CountingCenter()
        self.signals = signals
        recorder = MeetingRecorder(mic: AudioRecordingService(), systemAudio: system,
                                   displaySignals: MeetingRecorder.displaySignals.map { (center: signals, name: $0.name) })
        system.screenRecordingGranted = { true }
        system.askForScreenRecording = { _ in XCTFail("a join asks for nothing"); return false }
        system.openStream = { [unowned self] _, attempt in
            self.attemptsAt.append(self.second)
            guard self.displayAwake else { throw SystemAudioCaptureService.CaptureError.noDisplay }
            return self.opened(attempt)
        }
        recorder.systemJoinClock = { [unowned self] in self.start + .seconds(self.second) }
        recorder.systemJoinTicker = { [unowned self] _ in
            self.tickerCancelled = false
            return AnyCancellable { [unowned self] in self.tickerCancelled = true }
        }
    }

    /// The streams the attempts opened, in the order they opened.
    private(set) var streams: [FakeSystemStream] = []

    /// A stream opened for `attempt`.
    func opened(_ attempt: Int) -> FakeSystemStream {
        let stream = FakeSystemStream(attempt: attempt)
        streams.append(stream)
        return stream
    }

    /// Notes an attempt made now, for a test that opens the stream its own way.
    func noteAttempt() { attemptsAt.append(second) }

    /// What `start()` leaves when system audio did not come up: recording,
    /// on the microphone, the timeline begun, the join armed.
    func beginWithoutTheOtherSide() {
        recorder.isRecording = true
        recorder.micClockStart = start
        recorder.systemAudioDown = true
        recorder.armSystemJoin()
    }

    /// Runs the meeting on to `end`, ticking once a second as the app does;
    /// every attempt is let answer before the next tick.
    func run(to end: Double) async {
        while second < end {
            second += 1
            recorder.systemJoinTick()
            await settle()
        }
    }

    /// Lets the main actor run until `condition` holds, for a bounded while.
    func until(_ condition: () -> Bool) async {
        var turns = 0
        while !condition(), turns < 200 {
            await Task.yield()
            turns += 1
        }
    }

    /// Lets whatever the main actor has queued run: a setup answering late.
    func drain() async {
        for _ in 0..<50 { await Task.yield() }
    }

    /// Lets an attempt in flight answer.
    func settle() async {
        var turns = 0
        while system.isStarting, turns < 200 {
            await Task.yield()
            turns += 1
        }
    }
}

/// A notification center that counts the observers on it.
final class CountingCenter: NotificationCenter, @unchecked Sendable {
    private(set) var observing = 0

    override func addObserver(forName name: NSNotification.Name?, object obj: Any?, queue: OperationQueue?,
                              using block: @escaping @Sendable (Notification) -> Void) -> NSObjectProtocol {
        observing += 1
        return super.addObserver(forName: name, object: obj, queue: queue, using: block)
    }

    override func removeObserver(_ observer: Any) {
        observing -= 1
        super.removeObserver(observer)
    }
}

/// A capture the test opened: it counts its stops.
@MainActor
final class FakeSystemStream: SystemAudioStream {
    let attempt: Int
    private(set) var stops = 0

    init(attempt: Int) { self.attempt = attempt }

    func stopCapture() async throws { stops += 1 }
}

/// A setup that answers when the test says so.
@MainActor
final class Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
