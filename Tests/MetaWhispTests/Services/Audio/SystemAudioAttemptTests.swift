import AppKit
import Combine
import CoreMedia
import XCTest
@testable import MetaWhisp

/// TASK-59 review (Codex, MiniMax) — a meeting now asks for the other side for
/// as long as it runs, so every attempt, and every stream an attempt opens,
/// has to belong to exactly one owner: what a retired attempt does when it
/// finally answers cannot touch the attempt after it, or the next meeting.
@MainActor
final class SystemAudioAttemptTests: XCTestCase {

    // MARK: - Stopping

    /// stop() asked a later task to stop "the stream" and cleared the stream
    /// before that task ran: the task found nothing to stop, and the capture
    /// went on after the meeting.
    func testStoppingTheChannelStopsTheStreamItRanOn() async throws {
        let meeting = JoinHarness()
        meeting.displayAwake = true
        meeting.beginWithoutTheOtherSide()
        await meeting.run(to: 11)
        XCTAssertTrue(meeting.system.isRecording)
        let stream = try XCTUnwrap(meeting.streams.last)

        _ = meeting.recorder.stop()
        await meeting.drain()
        XCTAssertEqual(stream.stops, 1, "the meeting's stop stops the capture it recorded")
    }

    // MARK: - A setup that answers after its attempt was given up

    /// The late setup wrote its stream over the one the next attempt was
    /// recording on, then stopped and dropped "the stream": the recording's
    /// capture was left running with nothing to stop it.
    func testALateSetupStopsOnlyItsOwnStream() async throws {
        let meeting = JoinHarness()
        let late = Gate()
        var opens = 0
        meeting.system.openStream = { [unowned meeting] _, attempt in
            meeting.noteAttempt()
            opens += 1
            if opens == 1 { await late.wait() }   // the first answers long after its budget
            return meeting.opened(attempt)
        }
        meeting.beginWithoutTheOtherSide()
        await meeting.run(to: 30)                 // asked at 10, given up at 15, asked again at 25: up
        XCTAssertTrue(meeting.system.isRecording)
        let recording = try XCTUnwrap(meeting.streams.first)

        late.open()
        await meeting.drain()
        let stale = try XCTUnwrap(meeting.streams.last)
        XCTAssertFalse(stale === recording)
        XCTAssertEqual(stale.stops, 1, "the late setup stops what it opened")
        XCTAssertEqual(recording.stops, 0, "and nothing else")
        XCTAssertTrue(meeting.system.isRecording)

        _ = meeting.recorder.stop()
        await meeting.drain()
        XCTAssertEqual(recording.stops, 1, "the meeting's stop still reaches the capture it recorded")
    }

    /// The retired attempt's setup gave up when it found its generation gone,
    /// and its catch cleared the service's "starting" flag — the new
    /// attempt's. The recorder's next tick read the new attempt as finished
    /// and stopped it, though it was about to come up (Codex review). A late
    /// failure wrote its reason over the new attempt the same way.
    func testAnOldAttemptGivingUpDoesNotEndTheNewOne() async throws {
        for late in [CancellationError() as Error, SystemAudioCaptureService.CaptureError.noDisplay] {
            let meeting = JoinHarness()
            let first = Gate(), second = Gate()
            var opens = 0
            meeting.system.openStream = { [unowned meeting] _, attempt in
                meeting.noteAttempt()
                opens += 1
                if opens == 1 {                       // gives up long after its budget
                    await first.wait()
                    throw late
                }
                await second.wait()                   // the display, slow to answer
                return meeting.opened(attempt)
            }
            meeting.beginWithoutTheOtherSide()
            await meeting.run(to: 25)                 // asked at 10, given up at 15, asked again at 25
            XCTAssertTrue(meeting.system.isStarting)

            first.open()
            await meeting.drain()
            await meeting.run(to: 27)
            XCTAssertTrue(meeting.system.isStarting, "\(late): the new attempt is still being set up")
            XCTAssertNil(meeting.system.lastError, "\(late): an old attempt says nothing about the new one")

            second.open()
            await meeting.drain()
            await meeting.run(to: 28)
            XCTAssertTrue(meeting.system.isRecording, "\(late): the new attempt comes up")
            XCTAssertFalse(meeting.recorder.systemAudioDown)
            _ = meeting.recorder.stop()
        }
    }

    // MARK: - A buffer from an attempt that was given up

    /// A buffer the retired attempt's stream heard, reaching the main actor
    /// after the next attempt began, took that attempt's place on the
    /// timeline: padded to its own time, it put the other side at the wrong
    /// offset for the rest of the meeting (Codex, MiniMax).
    func testABufferFromARetiredAttemptCannotPlaceTheNextOne() async throws {
        let meeting = JoinHarness()
        let late = Gate()
        var retired: Int?
        meeting.system.openStream = { [unowned meeting] _, attempt in
            meeting.noteAttempt()
            if retired == nil {                       // the first answers long after its budget
                retired = attempt
                await late.wait()
            }
            return meeting.opened(attempt)
        }
        meeting.beginWithoutTheOtherSide()
        await meeting.run(to: 26)                     // asked at 10, given up at 15, up at 25
        XCTAssertTrue(meeting.system.isRecording)
        let current = try XCTUnwrap(meeting.streams.first)
        let old = try XCTUnwrap(retired)

        meeting.system.deliver([0.9], capturedAt: meeting.start + .seconds(16), attempt: old)
        meeting.system.deliver([0.5], capturedAt: meeting.start + .seconds(25.4), attempt: current.attempt)

        let index = MicRecovery.expectedSamples(elapsed: 25.4, sampleRate: MeetingRecorder.micSampleRate)
        XCTAssertEqual(meeting.system.placedLeadingSilence, index, "placed by its own first buffer")
        XCTAssertEqual(meeting.system.peekSamples(from: index, count: 1), [0.5])
        XCTAssertFalse(meeting.system.peekSamples(from: 0).contains(0.9), "nothing of the retired attempt")
        _ = meeting.recorder.stop()
        late.open()
        await meeting.drain()
    }

    /// The same across meetings: the last meeting's buffer, late, went into
    /// the next meeting's channel.
    func testABufferFromTheLastMeetingDoesNotReachTheNextOne() throws {
        let system = SystemAudioCaptureService()
        system.screenRecordingGranted = { true }
        system.askForScreenRecording = { _ in false }
        system.openStream = { _, attempt in FakeSystemStream(attempt: attempt) }
        try system.start(joining: nil)
        let lastMeeting = system.captureSession
        system.deliver([0.3], capturedAt: .now, attempt: lastMeeting)
        _ = system.stop()

        try system.start(joining: nil)                // the next meeting
        system.deliver([0.9], capturedAt: .now, attempt: lastMeeting)
        system.deliver([0.5], capturedAt: .now, attempt: system.captureSession)
        XCTAssertEqual(system.peekSamples(from: 0), [0.5], "the next meeting holds only its own sound")
        _ = system.stop()
    }

    // MARK: - A setup that never answers

    /// The budget only retired an attempt: its setup stayed suspended in the
    /// capture service, uncancelled, and with no ceiling on attempts a meeting
    /// added one every half minute for as long as it ran — all of them
    /// outliving the meeting (Codex, MiniMax).
    func testASetupThatNeverAnswersIsNotCalledAgainAndAgain() async throws {
        let meeting = JoinHarness()
        let never = Gate()
        let cancelled = SharedValue(0)
        meeting.system.openStream = { [unowned meeting] _, attempt in
            meeting.noteAttempt()
            await withTaskCancellationHandler {
                await never.wait()
            } onCancel: {
                cancelled.mutate { $0 += 1 }
            }
            return meeting.opened(attempt)
        }
        meeting.beginWithoutTheOtherSide()
        await meeting.run(to: 3600)

        XCTAssertEqual(meeting.attemptsAt.count, SystemAudioCaptureService.maxSetupsOut,
                       "two calls into a capture that never answers, not one every half minute")
        XCTAssertEqual(meeting.system.setupsOut, SystemAudioCaptureService.maxSetupsOut)
        XCTAssertEqual(cancelled.value, meeting.attemptsAt.count, "each was cancelled when its budget ran out")
        XCTAssertTrue(meeting.recorder.isRecording)
        XCTAssertTrue(meeting.recorder.systemAudioDown, "the meeting stays on the microphone")
        XCTAssertFalse(meeting.tickerCancelled, "and still asks for the other side")

        _ = meeting.recorder.stop()
        never.open()                                  // they answer after the meeting
        await meeting.drain()
        XCTAssertEqual(meeting.system.setupsOut, 0)
        XCTAssertTrue(meeting.streams.allSatisfy { $0.stops == 1 }, "each stops what it opened")
        XCTAssertFalse(meeting.system.isRecording)
    }

    /// A retired attempt that answers late keeps its place under the ceiling until the stream it opened has
    /// stopped. With the place given back first, streams whose stop never returned piled up past the ceiling
    /// (release review RC-2).
    func testARetiredAttemptHoldsItsPlaceUntilItsStreamHasStopped() async throws {
        let meeting = JoinHarness()
        let answer = Gate()
        let stream = SlowStopStream()
        meeting.system.openStream = { _, _ in
            await answer.wait()
            return stream
        }
        try meeting.system.start()
        await meeting.drain()
        XCTAssertEqual(meeting.system.setupsOut, 1)

        _ = meeting.system.stop()                     // given up while its setup is out
        answer.open()                                 // it answers late
        await meeting.drain()
        XCTAssertEqual(stream.stopsBegun, 1, "the retired attempt stops what it opened")
        XCTAssertEqual(meeting.system.setupsOut, 1, "and keeps its place until that stop returns")

        stream.gate.open()
        await meeting.drain()
        XCTAssertEqual(stream.stopsDone, 1)
        XCTAssertEqual(meeting.system.setupsOut, 0, "the place comes back once the stream has stopped")
    }

    /// The pair: the gate opens when a call answers. A hung setup returning,
    /// even ten minutes late, lets the next attempt through.
    func testOnceAHungSetupAnswersTheNextAttemptGoesThrough() async throws {
        let meeting = JoinHarness()
        let hung = [Gate(), Gate()]
        var opens = 0
        meeting.system.openStream = { [unowned meeting] _, attempt in
            meeting.noteAttempt()
            opens += 1
            if opens <= hung.count { await hung[opens - 1].wait() }
            guard meeting.displayAwake else { throw SystemAudioCaptureService.CaptureError.noDisplay }
            return meeting.opened(attempt)
        }
        meeting.beginWithoutTheOtherSide()
        await meeting.run(to: 600)
        XCTAssertEqual(meeting.attemptsAt.count, 2)

        meeting.displayAwake = true
        hung[0].open()                                // the first answers, ten minutes late
        await meeting.drain()
        await meeting.run(to: 600 + MeetingStartPolicy.slowSystemJoinDelaySeconds + 2)
        XCTAssertEqual(meeting.attemptsAt.count, 3, "asked again once a call came back")
        XCTAssertTrue(meeting.system.isRecording, "and the other side joins")
        XCTAssertFalse(meeting.recorder.systemAudioDown)
        _ = meeting.recorder.stop()
        hung[1].open()
        await meeting.drain()
        XCTAssertEqual(meeting.system.setupsOut, 0)
    }

    /// Stopping the meeting cancels the setup still in flight, and what it
    /// opens when it answers is stopped.
    func testStoppingTheMeetingCancelsTheSetupInFlight() async throws {
        let meeting = JoinHarness()
        let slow = Gate()
        let cancelled = SharedValue(0)
        meeting.system.openStream = { [unowned meeting] _, attempt in
            meeting.noteAttempt()
            await withTaskCancellationHandler {
                await slow.wait()
            } onCancel: {
                cancelled.mutate { $0 += 1 }
            }
            return meeting.opened(attempt)
        }
        meeting.beginWithoutTheOtherSide()
        await meeting.run(to: MeetingStartPolicy.systemJoinDelaySeconds + 1)
        XCTAssertTrue(meeting.system.isStarting)

        _ = meeting.recorder.stop()
        XCTAssertEqual(cancelled.value, 1, "the meeting's stop cancels its setup")
        slow.open()
        await meeting.drain()
        XCTAssertEqual(meeting.streams.first?.stops, 1)
        XCTAssertEqual(meeting.system.setupsOut, 0)
    }

    // MARK: - Memory

    /// Every attempt reserved five minutes of samples before its setup had
    /// answered — 19 MB for an attempt that, with no display, never delivers
    /// a sound (MiniMax). The buffer is reserved with the first sound.
    func testAnAttemptReservesNothingUntilItsFirstSound() async throws {
        let meeting = JoinHarness()
        let slow = Gate()
        meeting.system.openStream = { [unowned meeting] _, attempt in
            meeting.noteAttempt()
            await slow.wait()
            return meeting.opened(attempt)
        }
        meeting.beginWithoutTheOtherSide()
        await meeting.run(to: MeetingStartPolicy.systemJoinDelaySeconds + 1)
        XCTAssertTrue(meeting.system.isStarting)
        XCTAssertEqual(meeting.system.reservedSamples, 0, "nothing heard, nothing held")

        slow.open()
        await meeting.drain()
        XCTAssertTrue(meeting.system.isRecording)
        meeting.system.deliver([0.5], capturedAt: meeting.start + .seconds(11),
                               attempt: meeting.system.captureSession)
        XCTAssertGreaterThanOrEqual(meeting.system.reservedSamples,
                                    meeting.system.currentSampleCount + 16_000 * 300,
                                    "five minutes past its first sound, held from then on")
        _ = meeting.recorder.stop()
    }

    // MARK: - Listening for the displays

    /// The recorder dropped the tokens of the observers it added: they stayed
    /// on the system's centers for good, for every recorder made, whether or
    /// not a meeting was missing anything (Codex, MiniMax). It listens only
    /// while a meeting is missing the other side, and leaves nothing behind.
    func testTheRecorderListensOnlyWhileTheOtherSideIsMissing() async {
        let meeting = JoinHarness()
        XCTAssertEqual(meeting.signals.observing, 0, "no meeting, nothing to listen for")

        meeting.beginWithoutTheOtherSide()
        XCTAssertEqual(meeting.signals.observing, 3, "the displays, the Mac and the screen unlock")

        meeting.displayAwake = true
        await meeting.run(to: 12)
        XCTAssertTrue(meeting.system.isRecording)
        XCTAssertEqual(meeting.signals.observing, 0, "joined: nothing left to listen for")
        _ = meeting.recorder.stop()
    }

    func testStoppingTheMeetingStopsListening() async {
        let meeting = JoinHarness()
        meeting.beginWithoutTheOtherSide()
        await meeting.run(to: 30)
        _ = meeting.recorder.stop()
        XCTAssertEqual(meeting.signals.observing, 0)
    }

    func testARecorderThatIsGoneLeavesNoObserverBehind() {
        let center = CountingCenter()
        var recorder: MeetingRecorder? = MeetingRecorder(
            mic: AudioRecordingService(), systemAudio: SystemAudioCaptureService(),
            displaySignals: MeetingRecorder.displaySignals.map { (center: center, name: $0.name) })
        recorder?.systemJoinTicker = { _ in AnyCancellable {} }
        recorder?.isRecording = true
        recorder?.micClockStart = .now
        recorder?.systemAudioDown = true
        recorder?.armSystemJoin()
        XCTAssertEqual(center.observing, 3)

        weak let gone = recorder
        recorder = nil
        XCTAssertNil(gone)
        XCTAssertEqual(center.observing, 0, "a recorder that is gone listens for nothing")
    }

    /// A wake heard while the meeting's first attempt was still out was
    /// dropped — no join was armed yet — so the join, armed a moment later,
    /// waited its first ten seconds although the displays were back (MiniMax).
    func testAWakeWhileTheMeetingStartsIsHeardByTheJoin() async {
        let meeting = JoinHarness()
        meeting.recorder.isStarting = true
        meeting.recorder.listenForTheDisplays()       // start() listens before its first attempt
        meeting.displayAwake = true
        meeting.signals.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await meeting.drain()

        meeting.recorder.isStarting = false
        meeting.beginWithoutTheOtherSide()            // that attempt failed: the join is armed
        await meeting.settle()
        XCTAssertEqual(meeting.attemptsAt.first, 0, "asked the moment the join was armed, not ten seconds later")
        XCTAssertTrue(meeting.system.isRecording)
        _ = meeting.recorder.stop()
    }

    // MARK: - The attempt every buffer of a capture carries

    /// The setup's display-query counter shadowed its attempt, and the
    /// output captured the counter: every buffer of a capture said "attempt
    /// 1". A rejoin — generation 3, after a failed first attempt and its stop
    /// — found its display at once and lost every buffer while the channel
    /// reported itself up (TASK-59 re-review, Codex and MiniMax). The setup
    /// and the output run here as in the app; only the system's two steps are
    /// the test's.
    func testEveryBufferOfACaptureCarriesItsAttempt() async throws {
        let system = SystemAudioCaptureService()
        system.screenRecordingGranted = { true }
        system.askForScreenRecording = { _ in false }
        var displayThere = false
        var outputs: [AudioStreamOutput] = []
        system.openStream = { service, attempt in
            try await service.setupStream(
                attempt: attempt,
                listDisplays: {
                    guard displayThere else { throw SystemAudioCaptureService.CaptureError.noDisplay }
                    return (displays: [0], windows: 0)
                },
                capture: { _, output in
                    outputs.append(output)
                    return FakeSystemStream(attempt: attempt)
                })
        }

        try system.start(joining: nil)                // generation 1: no display
        await until { !system.isStarting }
        XCTAssertFalse(system.isRecording)
        _ = system.stop()                             // generation 2
        displayThere = true
        try system.start(joining: nil)                // generation 3: the display is there at once
        await until { system.isRecording }
        XCTAssertEqual(system.captureSession, 3)
        let third = try XCTUnwrap(outputs.last)

        third.received(try Self.screenAudio(frames: 4_800, value: 0.5))
        await until { system.currentSampleCount > 0 }
        XCTAssertGreaterThan(system.currentSampleCount, 0, "the capture's own buffer is taken")
        XCTAssertGreaterThan(system.audioLevel, 0)

        _ = system.stop()                             // generation 4
        try system.start(joining: nil)                // generation 5
        await until { system.isRecording }
        let fifth = try XCTUnwrap(outputs.last)
        XCTAssertFalse(fifth === third)
        third.received(try Self.screenAudio(frames: 4_800, value: 0.5))
        await drain()
        XCTAssertEqual(system.currentSampleCount, 0, "a retired capture's buffer is not")
        fifth.received(try Self.screenAudio(frames: 4_800, value: 0.5))
        await until { system.currentSampleCount > 0 }
        XCTAssertGreaterThan(system.currentSampleCount, 0, "the current capture's is")
        _ = system.stop()
    }

    /// A buffer as ScreenCaptureKit hands it over: 48 kHz, two channels,
    /// interleaved Float32.
    private static func screenAudio(frames: Int, value: Float) throws -> CMSampleBuffer {
        var description = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil,
                                                      magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                                      formatDescriptionOut: &format), noErr)
        let bytes = frames * 8
        var block: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes,
                                                          blockAllocator: nil, customBlockSource: nil,
                                                          offsetToData: 0, dataLength: bytes, flags: 0,
                                                          blockBufferOut: &block), noErr)
        let data = try XCTUnwrap(block)
        let samples = [Float](repeating: value, count: frames * 2)
        let copied = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: data,
                                          offsetIntoDestination: 0, dataLength: bytes)
        }
        XCTAssertEqual(copied, noErr)
        var buffer: CMSampleBuffer?
        XCTAssertEqual(CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: data, formatDescription: try XCTUnwrap(format), sampleCount: frames,
            presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &buffer), noErr)
        return try XCTUnwrap(buffer)
    }

    private func until(_ condition: () -> Bool) async {
        var turns = 0
        while !condition(), turns < 500 {
            await Task.yield()
            turns += 1
        }
    }

    private func drain() async {
        for _ in 0..<50 { await Task.yield() }
    }

    /// A start that ends without recording listens for nothing afterwards.
    func testAStartThatFailsStopsListening() {
        let meeting = JoinHarness()
        meeting.recorder.isStarting = true
        meeting.recorder.listenForTheDisplays()
        XCTAssertEqual(meeting.signals.observing, 3)
        meeting.recorder.startFailed("No audio available — did not come up within 5s")
        XCTAssertEqual(meeting.signals.observing, 0)
    }
}

/// The wiring of the start, read off the source like the app's other wiring tests.
final class SystemAudioJoinWiringTests: XCTestCase {

    private func source(_ path: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../\(path)").standardized
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The meeting listens before its first attempt, and stops listening when
    /// that attempt brought the other side.
    func testTheStartListensBeforeItsFirstAttempt() throws {
        let recorder = try source("Services/Audio/MeetingRecorder.swift")
        let start = try XCTUnwrap(recorder.range(of: "func start(manualMode: Bool = false"))
        let end = try XCTUnwrap(recorder.range(of: "func startFailed("))
        let body = String(recorder[start.upperBound..<end.lowerBound])
        let listen = try XCTUnwrap(body.range(of: "self.listenForTheDisplays()"), "start() listens")
        let attempt = try XCTUnwrap(body.range(of: "self.systemAudio.start(joining: nil"))
        XCTAssertLessThan(listen.lowerBound, attempt.lowerBound, "before its first attempt")
        XCTAssertTrue(body.contains("if self.systemAudioDown { self.armSystemJoin() } else { self.endSystemJoin() }"),
                      "and only until the other side is there")
    }
}

/// A stream whose stop returns when the test says so.
@MainActor
final class SlowStopStream: SystemAudioStream {
    let gate = Gate()
    private(set) var stopsBegun = 0
    private(set) var stopsDone = 0

    func stopCapture() async throws {
        stopsBegun += 1
        await gate.wait()
        stopsDone += 1
    }
}
