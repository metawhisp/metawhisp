import XCTest
@testable import MetaWhisp

/// Cloud chosen but out of reach — no Pro, no key of the user's own: the on-device engine transcribes in its place
/// (A4), and Settings says so in one quiet line under the engine picker, with no new control. The coordinator owns
/// which engine runs; the line follows it in every state.
@MainActor
final class SettingsEngineNoteTests: XCTestCase {
    private var saved: (engine: String, provider: String, groq: String, openai: String) = ("", "", "", "")
    private var savedPause: CloudDictationPause.Mark?

    override func setUp() {
        let settings = AppSettings.shared
        saved = (settings.transcriptionEngine, settings.cloudTranscriptionProvider, settings.groqKey, settings.openaiKey)
        savedPause = CloudDictationPause.mark
        CloudDictationPause.mark = nil
        settings.cloudTranscriptionProvider = "groq"
        settings.groqKey = ""
        settings.openaiKey = ""
    }

    override func tearDown() {
        let settings = AppSettings.shared
        settings.transcriptionEngine = saved.engine
        settings.cloudTranscriptionProvider = saved.provider
        settings.groqKey = saved.groq
        settings.openaiKey = saved.openai
        CloudDictationPause.mark = savedPause
    }

    private func coordinator(pro: Bool) -> TranscriptionCoordinator {
        TranscriptionCoordinator(recorder: FakeMicrophone(), whisperEngine: nil, textInserter: TextInsertionService(),
                                 soundService: SoundService(enabled: { false }), settings: AppSettings.shared,
                                 voiceQuestions: VoiceQuestionState(), cloudEngine: HeldEngine(answersAtOnce: true),
                                 openMicrophoneSettings: {}, proxyAvailable: { pro }, account: { "KEY-1" })
    }

    private func note(pro: Bool) -> String? {
        let flow = coordinator(pro: pro)
        return MainSettingsView.engineNote(onDeviceStandsInForCloud: flow.onDeviceStandsInForCloud, pausedUntil: flow.cloudPausedUntil)
    }

    /// TASK-26 changed the words: there is no plan called Pro to wait for any more — $5 or $15 brings cloud back.
    func testCloudChosenWithoutAPlanOrAKeySaysOnDeviceIsUsed() {
        AppSettings.shared.transcriptionEngine = "cloud"
        XCTAssertEqual(note(pro: false), "On-device is used until a plan or your own key is set.")
    }

    /// TASK-26 — the plan's cloud dictation used up: the line says so and when cloud comes back, not "until a plan".
    func testAUsedUpPeriodSaysWhenCloudComesBack() {
        AppSettings.shared.transcriptionEngine = "cloud"
        let reset = Date().addingTimeInterval(5 * 86400)
        _ = CloudDictationPause.limitReached(until: reset, account: "KEY-1")
        XCTAssertEqual(note(pro: true), TranscriptionCoordinator.cloudDictationPausedLine(until: reset))
        XCTAssertEqual(note(pro: false), "On-device is used until a plan or your own key is set.", "the plan ended too")
        AppSettings.shared.groqKey = "gsk_test"
        XCTAssertNil(note(pro: true), "the user's own key keeps cloud in use")
        AppSettings.shared.groqKey = ""
        _ = CloudDictationPause.limitReached(until: Date().addingTimeInterval(-1), account: "KEY-1")
        XCTAssertNil(note(pro: true), "past the reset, cloud is back")
    }

    /// The paired cases: cloud in use — Pro, or the user's own key — and the on-device choice have no line.
    func testCloudInUseOrOnDeviceChosenHasNoLine() {
        AppSettings.shared.transcriptionEngine = "cloud"
        XCTAssertNil(note(pro: true), "Pro")
        AppSettings.shared.groqKey = "gsk_test"
        XCTAssertNil(note(pro: false), "the user's own key")
        AppSettings.shared.groqKey = ""
        AppSettings.shared.transcriptionEngine = "ondevice"
        XCTAssertNil(note(pro: false), "on-device chosen")
        XCTAssertNil(note(pro: true), "on-device chosen, with Pro")
    }

    /// A key for the other provider is no key for the chosen one: the line stays.
    func testAKeyForTheOtherProviderKeepsTheLine() {
        AppSettings.shared.transcriptionEngine = "cloud"
        AppSettings.shared.openaiKey = "sk-test"
        XCTAssertNotNil(note(pro: false))
    }

    /// The line sits under the engine picker and adds no control.
    func testTheLineSitsUnderThePickerAndAddsNoControl() throws {
        let code = try OnboardingWindowTests.codeLines(of: "Views/Windows/MainSettingsView.swift")
        let picker = try XCTUnwrap(code.firstIndex { $0.contains("engineButton(\"Cloud\"") })
        let line = try XCTUnwrap(code.firstIndex { $0.contains("Self.engineNote(onDeviceStandsInForCloud:") })
        XCTAssertLessThan(picker, line)
        XCTAssertLessThan(line - picker, 6, "right under it")
        XCTAssertFalse(code[line...(line + 3)].contains { $0.contains("Button") || $0.contains("Toggle") })
    }
}
