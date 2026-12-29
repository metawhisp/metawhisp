import XCTest
@testable import MetaWhisp

/// A meeting is abandoned only when there is nothing left to record.
///
/// `start()` treated the two channels differently: a microphone that failed to
/// come up was survivable — the meeting ran on system audio, the banner said
/// so, and recovery kept trying to bring the mic in — but a system channel
/// that failed aborted the whole meeting, microphone included. Three calendar
/// auto-starts died that way (owner's log, 2026-09-15 08:30, 2026-09-16 08:30
/// and 12:00): system audio did not come up inside the 5-second budget, and
/// the meeting was thrown away rather than recorded from the microphone alone.
///
/// The banner the owner saw — `System audio failed: … CancellationError` — was
/// our own abort reported as a system failure. The defect is not the wording:
/// it is that one dead channel took the other down with it.
final class MeetingStartPolicyTests: XCTestCase {

    // MARK: - What a start does with what it has

    func testBothChannelsUpRecordsBoth() {
        XCTAssertEqual(MeetingStartPolicy.start(micAvailable: true, systemAvailable: true),
                       .record(mic: true, system: true))
    }

    /// The bug, stated as a test: the microphone was available every one of
    /// those three mornings.
    func testADeadSystemChannelStillRecordsTheMic() {
        XCTAssertEqual(MeetingStartPolicy.start(micAvailable: true, systemAvailable: false),
                       .record(mic: true, system: false),
                       "a meeting with one working channel is a meeting, not a failure")
    }

    /// The direction that already worked keeps working.
    func testADeadMicStillRecordsTheSystemChannel() {
        XCTAssertEqual(MeetingStartPolicy.start(micAvailable: false, systemAvailable: true),
                       .record(mic: false, system: true))
    }

    func testOnlyBothChannelsDownAbandonsTheMeeting() {
        XCTAssertEqual(MeetingStartPolicy.start(micAvailable: false, systemAvailable: false),
                       .abandon)
    }

    // MARK: - The missing channel is chased for as long as the meeting runs

    /// A meeting that started without the other side keeps asking for it —
    /// the same courtesy `armMicRecovery` extends to a dead microphone.
    func testTheSystemChannelIsChasedWhileTheMeetingRuns() {
        XCTAssertTrue(MeetingStartPolicy.shouldChaseSystem(isRecording: true, systemUp: false))
    }

    func testAChannelThatCameBackIsNotChased() {
        XCTAssertFalse(MeetingStartPolicy.shouldChaseSystem(isRecording: true, systemUp: true))
    }

    func testNothingIsChasedAfterTheMeetingEnds() {
        XCTAssertFalse(MeetingStartPolicy.shouldChaseSystem(isRecording: false, systemUp: false))
    }

    /// TASK-59: the chase gave up after five tries, ten seconds apart, and
    /// the displays that woke two minutes into the meeting were never asked
    /// about again. There is no ceiling; the meeting's end is what ends it.
    func testTheChaseHasNoCeilingWhileTheMeetingRuns() {
        var join = SystemJoinEpisode(now: 0)
        var now: TimeInterval = 0
        for _ in 0..<1000 {
            now = join.nextAttemptAt
            XCTAssertTrue(join.shouldAttempt(at: now))
            join.noteAttempt(at: now)
            join.attemptEnded(at: now + 2)
        }
        XCTAssertEqual(join.attempts, 1000)
        XCTAssertTrue(join.shouldAttempt(at: join.nextAttemptAt), "a thousand misses in, it still asks")
    }

    /// …at a pace that cannot spin: five tries ten seconds apart for a
    /// ScreenCaptureKit hiccup, then one every thirty seconds.
    func testTheFirstTriesAreTenSecondsApartThenThirty() {
        XCTAssertEqual(MeetingStartPolicy.systemJoinDelay(afterAttempts: 0), 10)
        XCTAssertEqual(MeetingStartPolicy.systemJoinDelay(afterAttempts: 4), 10)
        XCTAssertEqual(MeetingStartPolicy.systemJoinDelay(afterAttempts: 5), 30)
        XCTAssertEqual(MeetingStartPolicy.systemJoinDelay(afterAttempts: 500), 30)
    }

    /// The displays woke: the next attempt is due now — or, with one in
    /// flight, the moment it ends without the channel. Once: the pace after
    /// it is the pace before it.
    func testAWakeMakesTheNextAttemptDueNow() {
        var join = SystemJoinEpisode(now: 0)
        join.askNow(at: 3)
        XCTAssertTrue(join.shouldAttempt(at: 3))
        join.noteAttempt(at: 3)
        join.askNow(at: 4)                      // woke again while it is in flight
        XCTAssertFalse(join.shouldAttempt(at: 4), "one attempt at a time")
        join.attemptEnded(at: 5)
        XCTAssertTrue(join.shouldAttempt(at: 5), "asked again the moment the attempt in flight failed")
        join.noteAttempt(at: 5)
        join.attemptEnded(at: 6)
        XCTAssertFalse(join.shouldAttempt(at: 15))
        XCTAssertTrue(join.shouldAttempt(at: 16), "then the usual pace")
    }

    /// One attempt at a time, and the next is due a delay after the last one
    /// ended — a slow setup is not followed by another at once.
    func testTheNextAttemptIsDueADelayAfterTheLastEnded() {
        var join = SystemJoinEpisode(now: 100)
        XCTAssertFalse(join.shouldAttempt(at: 109))
        XCTAssertTrue(join.shouldAttempt(at: 110))
        join.noteAttempt(at: 110)
        XCTAssertFalse(join.shouldAttempt(at: 200), "an attempt is in flight")
        join.attemptEnded(at: 114)
        XCTAssertFalse(join.shouldAttempt(at: 123))
        XCTAssertTrue(join.shouldAttempt(at: 124))
    }
}

/// A channel that joins mid-meeting joins at the second it actually arrived.
/// The buffers are flat and mixing pairs index 0 with index 0, so a late
/// channel with no leading silence would put the other side's voice at the
/// start of the meeting — a recording that lies about when things were said.
final class SystemChannelPlacementTests: XCTestCase {

    func testAChannelJoiningLateIsPaddedForWhatItMissed() {
        XCTAssertEqual(SystemAudioCaptureService.leadingSilenceSamples(seconds: 30, rate: 16_000), 480_000)
        XCTAssertEqual(SystemAudioCaptureService.leadingSilenceSamples(seconds: 0.5, rate: 16_000), 8_000)
    }

    func testAChannelThatWasNeverLateIsNotPadded() {
        XCTAssertEqual(SystemAudioCaptureService.leadingSilenceSamples(seconds: 0, rate: 16_000), 0)
        XCTAssertEqual(SystemAudioCaptureService.leadingSilenceSamples(seconds: -3, rate: 16_000), 0,
                       "a clock that ran backwards is not a reason to invent audio")
    }

    /// TASK-59 — a channel joining a running meeting is placed by when its
    /// first audio arrived, on the clock the microphone's timeline runs on,
    /// not by when it was asked for. ScreenCaptureKit answers in a tenth of a
    /// second or in several — more just after the displays wake — and padding
    /// measured at the ask put the other side that much early against the
    /// microphone; measured on the wall clock it also counted a sleep the
    /// microphone's timeline does not.
    ///
    /// This places the other side at the timeline's own sample of that instant.
    /// The microphone's first buffer of a bind is not proven here: when it
    /// arrives late it forgives the host clock's jitter allowance
    /// (`MicRecovery.jitterAllowanceSeconds`) and sits up to that much earlier
    /// (release review, a known gap kept with the callback-delay P2).
    @MainActor
    func testTheOtherSidesFirstSoundLandsAtTheTimelineSampleOfItsInstant() throws {
        let mic = AudioRecordingService()
        mic.beginTimeline()
        let meetingStart = try XCTUnwrap(mic.timelineStart)
        let system = joiningChannel()
        try system.start(joining: meetingStart)
        defer { _ = system.stop() }

        // The stream answered two and a half seconds after it was asked.
        system.deliver([0.25, -0.25], capturedAt: meetingStart + .seconds(2.5), attempt: system.captureSession)

        let micIndex = MicRecovery.expectedSamples(elapsed: 2.5, sampleRate: MeetingRecorder.micSampleRate)
        XCTAssertEqual(system.placedLeadingSilence, micIndex,
                       "the other side's first sound sits at the timeline's sample of the same instant")
        XCTAssertEqual(system.peekSamples(from: micIndex, count: 2), [0.25, -0.25])
        XCTAssertTrue(system.peekSamples(from: 0, count: micIndex).allSatisfy { $0 == 0 },
                      "before the join the other side is silence, not shifted audio")
        let mixed = MeetingRecorder.mix(mic: [Float](repeating: 0, count: micIndex + 2),
                                        system: system.peekSamples(from: 0, count: micIndex + 2))
        XCTAssertEqual(mixed[micIndex], 0.25, "and the mix pairs them there")
    }

    /// Placed once: the buffers after the first follow it.
    @MainActor
    func testOnlyTheFirstBufferOfAJoinIsPlaced() throws {
        let meetingStart = SuspendingClock.now
        let system = joiningChannel()
        try system.start(joining: meetingStart)
        defer { _ = system.stop() }
        system.deliver([0.1, 0.1], capturedAt: meetingStart + .seconds(1), attempt: system.captureSession)
        system.deliver([0.2], capturedAt: meetingStart + .seconds(4), attempt: system.captureSession)
        XCTAssertEqual(system.placedLeadingSilence, 16_000)
        XCTAssertEqual(system.currentSampleCount, 16_000 + 3)
    }

    /// The channel that begins the meeting is its timeline's start.
    @MainActor
    func testAChannelThatBeginsTheMeetingIsNotPadded() throws {
        let system = joiningChannel()
        try system.start(joining: nil)
        defer { _ = system.stop() }
        system.deliver([0.1], capturedAt: SuspendingClock.now + .seconds(5), attempt: system.captureSession)
        XCTAssertEqual(system.placedLeadingSilence, 0)
        XCTAssertEqual(system.currentSampleCount, 1)
    }

    /// A capture whose stream the test opens, and that asks for nothing.
    @MainActor
    private func joiningChannel() -> SystemAudioCaptureService {
        let system = SystemAudioCaptureService()
        system.screenRecordingGranted = { true }
        system.askForScreenRecording = { _ in false }
        system.openStream = { _, attempt in FakeSystemStream(attempt: attempt) }
        return system
    }
}
