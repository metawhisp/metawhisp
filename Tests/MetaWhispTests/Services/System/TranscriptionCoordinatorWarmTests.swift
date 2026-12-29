import XCTest
@testable import MetaWhisp

// TASK-74 step 4: real coordinator starts with fake audio and an intercepted cloud transport.
@MainActor
final class TranscriptionCoordinatorWarmTests: XCTestCase {
    private var savedEngine = ""
    private var savedPause: CloudDictationPause.Mark?

    override func setUpWithError() throws {
        savedEngine = AppSettings.shared.transcriptionEngine
        savedPause = CloudDictationPause.mark
        AppSettings.shared.transcriptionEngine = "cloud"
        CloudDictationPause.mark = nil
    }

    override func tearDownWithError() throws {
        AppSettings.shared.transcriptionEngine = savedEngine
        CloudDictationPause.mark = savedPause
    }

    private func coordinator(_ microphone: FakeMicrophone, probe: WarmProbe) -> TranscriptionCoordinator {
        microphone.recording = []
        var insertion = TextInsertionService.System()
        insertion.frontmost = { nil }
        return TranscriptionCoordinator(
            recorder: microphone, whisperEngine: HeldEngine(answersAtOnce: true),
            textInserter: TextInsertionService(system: insertion),
            soundService: SoundService(enabled: { false }), settings: .shared,
            voiceQuestions: VoiceQuestionState(), cloudEngine: probe.engine(),
            openMicrophoneSettings: {}, proxyAvailable: { true }, meetingProxyAvailable: { true },
            account: { "test-license-a" })
    }

    func testSuccessfulCloudDictationStartWarmsOnce() async {
        let probe = WarmProbe()
        let microphone = FakeMicrophone()
        let flow = coordinator(microphone, probe: probe)
        flow.startPTT()
        XCTAssertEqual(flow.stage, .recording)
        await fulfillment(of: [probe.sent], timeout: 1)
        flow.startPTT() // An already running capture is not another start.
        XCTAssertEqual(probe.calls.count, 1)
        XCTAssertNil(flow.lastError)
        flow.stopPTT()
    }

    func testLocalEngineStartDoesNotWarm() async {
        AppSettings.shared.transcriptionEngine = "ondevice"
        let probe = WarmProbe()
        probe.sent.isInverted = true
        let flow = coordinator(FakeMicrophone(), probe: probe)
        flow.startPTT()
        XCTAssertEqual(flow.stage, .recording)
        await fulfillment(of: [probe.sent], timeout: 0.1)
        XCTAssertTrue(probe.usageReads.isEmpty)
        flow.stopPTT()
    }

    func testMicrophoneDeniedStartDoesNotWarm() async {
        let probe = WarmProbe()
        probe.sent.isInverted = true
        let microphone = FakeMicrophone()
        microphone.hasPermission = false
        let flow = coordinator(microphone, probe: probe)
        flow.startPTT()
        await fulfillment(of: [probe.sent], timeout: 0.1)
        XCTAssertEqual(flow.stage, .idle)
        XCTAssertEqual(flow.lastError, TranscriptionCoordinator.microphoneDenied)
        XCTAssertTrue(probe.usageReads.isEmpty)
    }

    func testSynchronousAndAsynchronousMicrophoneFailuresDoNotWarm() async {
        for delayed in [false, true] {
            let probe = WarmProbe()
            probe.sent.isInverted = true
            let microphone = FakeMicrophone()
            if delayed { microphone.bindError = URLError(.cannotOpenFile) }
            else { microphone.startError = URLError(.cannotOpenFile) }
            let flow = coordinator(microphone, probe: probe)
            flow.startPTT()
            await fulfillment(of: [probe.sent], timeout: 0.1)
            XCTAssertEqual(flow.stage, .idle)
            XCTAssertNotNil(flow.lastError)
            XCTAssertTrue(probe.usageReads.isEmpty)
        }
    }

    func testFailedOrTimedOutWarmLeavesRecordingErrorAndPauseUntouched() async {
        for reply in [WarmProbe.Reply.status(401), .status(403), .status(429), .status(500),
                      .failure(.cannotFindHost), .failure(.timedOut)] {
            let probe = WarmProbe(reply: reply)
            let microphone = FakeMicrophone()
            let flow = coordinator(microphone, probe: probe)
            flow.startPTT()
            await fulfillment(of: [probe.finished], timeout: 1)
            await Task.yield()
            XCTAssertEqual(flow.stage, .recording)
            XCTAssertTrue(microphone.isRecording)
            XCTAssertNil(flow.lastError)
            XCTAssertNil(CloudDictationPause.mark)
            XCTAssertEqual(probe.calls.count, 1)
            flow.stopPTT()
        }
    }

    func testNeverAnsweringWarmDoesNotDelayStartOrStopAndDoesNotRetry() async {
        let probe = WarmProbe(reply: .held)
        let microphone = FakeMicrophone()
        let flow = coordinator(microphone, probe: probe)
        flow.startPTT()
        XCTAssertEqual(flow.stage, .recording, "Capture must start without awaiting warm")
        await fulfillment(of: [probe.sent], timeout: 1)
        XCTAssertEqual(flow.stage, .recording)
        XCTAssertNil(flow.lastError)
        XCTAssertNil(CloudDictationPause.mark)
        flow.stopPTT()
        XCTAssertEqual(flow.stage, .idle, "Stopping must not await the held transport either")
        XCTAssertEqual(probe.calls.count, 1)
        probe.release() // Release only for test cleanup; the recording already ended.
        await fulfillment(of: [probe.finished], timeout: 1)
        XCTAssertNil(flow.lastError)
    }

    func testMeetingEngineSelectionDoesNotWarm() async {
        let probe = WarmProbe()
        probe.sent.isInverted = true
        let flow = coordinator(FakeMicrophone(), probe: probe)
        _ = flow.meetingUsesCloud
        await fulfillment(of: [probe.sent], timeout: 0.1)
        XCTAssertTrue(probe.usageReads.isEmpty)
    }
}
