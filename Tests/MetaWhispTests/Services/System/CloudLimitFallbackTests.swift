import XCTest
@testable import MetaWhisp

/// TASK-26 (owner decision 2) — when this period's cloud dictation is used up, dictation keeps working on this Mac:
/// the recording the server refused is transcribed on the on-device engine, and dictation stays there, on the same
/// hotkey, until the paid period's end, when cloud comes back by itself.
/// Through the real coordinator with a fake microphone, a cloud engine that answers "used up" and an on-device engine;
/// the app's settings and the pause are put back after.
@MainActor
final class CloudLimitFallbackTests: XCTestCase {
    private struct Saved {
        let engine, provider, groq, openai: String
        let autoSubmit: Bool
        let pause: CloudDictationPause.Mark?
    }

    private static let account = "KEY-1"
    private var saved: Saved!
    private let onDevice = HeldEngine(text: "said on this Mac", answersAtOnce: true)

    override func setUp() {
        let settings = AppSettings.shared
        saved = Saved(engine: settings.transcriptionEngine, provider: settings.cloudTranscriptionProvider,
                      groq: settings.groqKey, openai: settings.openaiKey, autoSubmit: settings.autoSubmit,
                      pause: CloudDictationPause.mark)
        settings.transcriptionEngine = "cloud"
        settings.cloudTranscriptionProvider = "groq"
        settings.groqKey = ""
        settings.openaiKey = ""
        settings.autoSubmit = false        // nothing is pasted
        CloudDictationPause.mark = nil
    }

    override func tearDown() {
        let settings = AppSettings.shared
        settings.transcriptionEngine = saved.engine
        settings.cloudTranscriptionProvider = saved.provider
        settings.groqKey = saved.groq
        settings.openaiKey = saved.openai
        settings.autoSubmit = saved.autoSubmit
        CloudDictationPause.mark = saved.pause
    }

    /// A cloud engine whose period is used up: a transcription through the plan is refused with the period's end, as
    /// the real engine refuses it (`CloudDictationPause.limitReached`). While the pause stands, a key of the user's own
    /// takes it — as the real engine sends it there — when the test gives one.
    private final class UsedUpCloud: TranscriptionEngine, @unchecked Sendable {
        let name = "Used-up cloud"
        let isModelLoaded = true
        let resetAt: Date
        let ownKeyText: String?
        private let lock = NSLock()
        private var callCount = 0
        var calls: Int { lock.withLock { callCount } }
        init(resetAt: Date, ownKeyText: String? = nil) {
            self.resetAt = resetAt
            self.ownKeyText = ownKeyText
        }
        func loadModel(_ modelName: String, progressHandler: (@Sendable (Double) -> Void)?) async throws {}
        func unloadModel() async {}
        func transcribe(audioSamples: [Float], language: String?, promptWords: [String], countUsage: Bool) async throws -> TranscriptionResult {
            lock.withLock { callCount += 1 }
            if let ownKeyText, CloudDictationPause.pausedUntil(account: CloudLimitFallbackTests.account) != nil {
                return TranscriptionResult(text: ownKeyText, language: "en", duration: 1, processingTime: 0.1, segments: [])
            }
            throw CloudDictationPause.limitReached(until: resetAt, account: CloudLimitFallbackTests.account)
        }
    }

    /// `meetingProxy`: the plan's proxy takes meeting audio — $15 and legacy Pro; $5 does not.
    private func flow(cloud: any TranscriptionEngine, meetingProxy: Bool = true, account: String = account) -> TranscriptionCoordinator {
        TranscriptionCoordinator(recorder: FakeMicrophone(), whisperEngine: onDevice, textInserter: TextInsertionService(),
                                 soundService: SoundService(enabled: { false }), settings: AppSettings.shared,
                                 voiceQuestions: VoiceQuestionState(), cloudEngine: cloud, openMicrophoneSettings: {},
                                 proxyAvailable: { true }, meetingProxyAvailable: { meetingProxy }, account: { account })
    }

    private func dictate(_ flow: TranscriptionCoordinator) {
        flow.startPTT()
        flow.stopPTT()
        let deadline = Date().addingTimeInterval(3)
        while flow.stage != .idle, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    func testTheRecordingTheCloudRefusedIsTranscribedOnThisMac() {
        let cloud = UsedUpCloud(resetAt: Date().addingTimeInterval(5 * 86400))
        let flow = flow(cloud: cloud)
        XCTAssertTrue(flow.usesCloud)
        dictate(flow)
        XCTAssertEqual(flow.lastResult?.text, "said on this Mac")
        XCTAssertEqual(flow.lastError, TranscriptionCoordinator.cloudDictationPausedLine(until: cloud.resetAt))
        XCTAssertEqual(cloud.calls, 1)
        XCTAssertEqual(onDevice.calls, 1)
    }

    func testDictationStaysOnThisMacUntilThePeriodEnds() {
        let reset = Date().addingTimeInterval(5 * 86400)
        let cloud = UsedUpCloud(resetAt: reset)
        let flow = flow(cloud: cloud)
        dictate(flow)
        XCTAssertFalse(flow.usesCloud, "paused until the reset")
        XCTAssertEqual(CloudDictationPause.pausedUntil(account: Self.account)?.timeIntervalSince1970 ?? 0,
                       reset.timeIntervalSince1970, accuracy: 0.001)
        dictate(flow)
        XCTAssertEqual(cloud.calls, 1, "the cloud is not asked again before the reset")
        XCTAssertEqual(onDevice.calls, 2)
    }

    /// The pause's release: its date passing — no relaunch, no click.
    func testCloudComesBackAtTheReset() {
        _ = CloudDictationPause.limitReached(until: Date().addingTimeInterval(-1), account: Self.account)
        XCTAssertTrue(flow(cloud: UsedUpCloud(resetAt: Date())).usesCloud)
    }

    /// The user's own key is not the plan's allowance: it keeps cloud in use while the plan's cloud dictation is paused.
    func testAKeyOfTheUsersOwnStaysInUseWhileThePlanIsPaused() {
        _ = CloudDictationPause.limitReached(until: Date().addingTimeInterval(86400), account: Self.account)
        AppSettings.shared.groqKey = "gsk_test"
        XCTAssertTrue(flow(cloud: UsedUpCloud(resetAt: Date())).usesCloud)
    }

    /// Codex app review 1, P1 2 — with a key of the user's own the refused recording is not lost: it goes again to the
    /// cloud engine, which now sends it with that key, and the text comes back.
    func testAKeyOfTheUsersOwnTakesTheRecordingThePlanRefused() {
        AppSettings.shared.groqKey = "gsk_test"
        let cloud = UsedUpCloud(resetAt: Date().addingTimeInterval(86400), ownKeyText: "said through my own key")
        let flow = flow(cloud: cloud)
        dictate(flow)
        XCTAssertEqual(flow.lastResult?.text, "said through my own key")
        XCTAssertEqual(cloud.calls, 2)
        XCTAssertEqual(onDevice.calls, 0)
        // Codex app review 2, P2 — the notice says where the dictation went: the user's own key, not this Mac.
        XCTAssertNotEqual(flow.lastError, TranscriptionCoordinator.cloudDictationPausedLine(until: cloud.resetAt))
        XCTAssertEqual(flow.lastError, TranscriptionCoordinator.cloudDictationOwnKeyLine(until: cloud.resetAt))
    }

    /// Codex app review 1, P1 1 — the pause is the account's own: another account signed in on this Mac, or an answer
    /// for the account signed out, pauses nothing of it. The license key itself is never written down.
    func testThePauseIsTheAccountsOwn() {
        _ = CloudDictationPause.limitReached(until: Date().addingTimeInterval(86400), account: Self.account)
        XCTAssertNil(CloudDictationPause.pausedUntil(account: "KEY-2"))
        XCTAssertNil(CloudDictationPause.pausedUntil(account: nil))
        XCTAssertTrue(flow(cloud: UsedUpCloud(resetAt: Date()), account: "KEY-2").usesCloud)
        XCTAssertFalse(flow(cloud: UsedUpCloud(resetAt: Date())).usesCloud)
        XCTAssertNotEqual(CloudDictationPause.mark?.account, Self.account, "a digest, not the key")
    }

    /// Codex app review 1, P1 3 — the pause is dictation's: on $15 a meeting still goes to the cloud, where its own
    /// minutes are.
    func testMeetingsOfTheFullPlanStayInTheCloudWhileDictationIsPaused() async {
        let cloud = UsedUpCloud(resetAt: Date())
        let flow = flow(cloud: cloud, meetingProxy: true)
        _ = CloudDictationPause.limitReached(until: Date().addingTimeInterval(86400), account: Self.account)
        XCTAssertFalse(flow.usesCloud)
        XCTAssertTrue(flow.meetingUsesCloud)
        let engine = await flow.engineWhenReady(within: .zero, for: .meeting)
        XCTAssertTrue(engine === cloud)
    }

    /// Codex app review 1, P2 8 — the $5 plan's proxy takes no meeting audio: a meeting runs on this Mac, as on Free,
    /// while dictation stays in the cloud; a key of the user's own takes meetings to the cloud.
    func testMeetingsOfTheFiveDollarPlanRunOnThisMac() async {
        let cloud = UsedUpCloud(resetAt: Date())
        let flow = flow(cloud: cloud, meetingProxy: false)
        XCTAssertTrue(flow.usesCloud)
        XCTAssertFalse(flow.meetingUsesCloud)
        let meeting = await flow.engineWhenReady(within: .zero, for: .meeting)
        XCTAssertTrue(meeting === onDevice)
        let dictation = await flow.engineWhenReady(within: .zero, for: .dictation)
        XCTAssertTrue(dictation === cloud)
        AppSettings.shared.groqKey = "gsk_test"
        XCTAssertTrue(flow.meetingUsesCloud, "the user's own key")
    }

    /// A meeting no engine took says why: on $5 with cloud dictation in use, that meetings in the cloud are the $15
    /// plan's, and where the recording is; otherwise which engine was not ready.
    func testAMeetingNoEngineTookSaysWhy() {
        let folder = URL(fileURLWithPath: "/tmp/meeting-audio/mic.wav")
        let five = TranscriptionCoordinator.meetingNotTranscribed(cloudDictationOnly: true, meetingUsesCloud: false, savedAt: folder)
        XCTAssertTrue(five.hasPrefix(CloudWhisperEngine.meetingNeedsFull), five)
        XCTAssertTrue(five.contains("/tmp/meeting-audio"), five)
        XCTAssertEqual(TranscriptionCoordinator.meetingNotTranscribed(cloudDictationOnly: false, meetingUsesCloud: false, savedAt: folder),
                       "On-device transcription not ready — the meeting audio is saved in /tmp/meeting-audio")
        XCTAssertEqual(TranscriptionCoordinator.meetingNotTranscribed(cloudDictationOnly: false, meetingUsesCloud: false, savedAt: nil),
                       "On-device transcription not ready — open Settings and select a model")
    }
}
