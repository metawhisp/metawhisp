import XCTest
@testable import MetaWhisp

/// TASK-26 (owner, 2026-12-02 and 12-03) — the $5 plan has no screen reading and no meetings: the screen is not read and
/// calls are not watched, whatever its switches say from before — unless the user has a key that works: the chosen text provider's opens both, the chosen transcription provider's opens calls. The switches are
/// the user's and stay as they are: they work again with $15, or with such a key. Free and the plans with everything are
/// as they were.
@MainActor
final class ScreenAndCallsTests: XCTestCase {
    private var saved: (plan: String?, isPro: Bool, cloud: Bool, screen: Bool, meetings: Bool, openai: String, groq: String, cerebras: String, provider: String, speech: String)!

    override func setUp() {
        let license = LicenseService.shared, settings = AppSettings.shared
        saved = (license.plan, license.isPro, license.hasCloudDictation, settings.screenContextEnabled,
                 settings.meetingRecordingEnabled, settings.openaiKey, settings.groqKey, settings.cerebrasKey,
                 settings.llmProvider, settings.cloudTranscriptionProvider)
        settings.openaiKey = ""
        settings.groqKey = ""
        settings.cerebrasKey = ""
        settings.llmProvider = "openai"
        settings.cloudTranscriptionProvider = "groq"
        settings.screenContextEnabled = true
        settings.meetingRecordingEnabled = true
    }

    override func tearDown() {
        let license = LicenseService.shared, settings = AppSettings.shared
        license.plan = saved.plan
        license.isPro = saved.isPro
        license.hasCloudDictation = saved.cloud
        settings.screenContextEnabled = saved.screen
        settings.meetingRecordingEnabled = saved.meetings
        settings.openaiKey = saved.openai
        settings.groqKey = saved.groq
        settings.cerebrasKey = saved.cerebras
        settings.llmProvider = saved.provider
        settings.cloudTranscriptionProvider = saved.speech
    }

    private func onPlan(_ plan: String?, full: Bool, paid: Bool) {
        let license = LicenseService.shared
        license.plan = plan
        license.isPro = full
        license.hasCloudDictation = paid
    }

    func testOnlyTheFiveDollarPlanWithoutAWorkingKeyIsClosed() {
        for plan in [LicensePlan.free, .full, .legacy] {
            XCTAssertTrue(ScreenAndCalls.screenOpen(plan: plan, textKey: false), "\(plan)")
            XCTAssertTrue(ScreenAndCalls.callsOpen(plan: plan, textKey: false, speechKey: false), "\(plan)")
        }
        XCTAssertFalse(ScreenAndCalls.screenOpen(plan: .transcription, textKey: false))
        XCTAssertTrue(ScreenAndCalls.screenOpen(plan: .transcription, textKey: true))
        XCTAssertFalse(ScreenAndCalls.callsOpen(plan: .transcription, textKey: false, speechKey: false))
        XCTAssertTrue(ScreenAndCalls.callsOpen(plan: .transcription, textKey: true, speechKey: false))
        XCTAssertTrue(ScreenAndCalls.callsOpen(plan: .transcription, textKey: false, speechKey: true))
    }

    func testOnFiveDollarsTheSwitchesAreOffInForceAndKeptAsTheyAre() {
        let settings = AppSettings.shared
        onPlan("transcription", full: false, paid: true)
        XCTAssertFalse(settings.screenContextOn)
        XCTAssertFalse(settings.meetingsOn)
        XCTAssertTrue(settings.screenContextEnabled, "the user's choice stays")
        XCTAssertTrue(settings.meetingRecordingEnabled)
        onPlan("full", full: true, paid: true)
        XCTAssertTrue(settings.screenContextOn, "back with $15")
        XCTAssertTrue(settings.meetingsOn)
    }

    /// Owner, 2026-12-03 — only a key that works: one whose provider is not chosen opens nothing.
    func testOnlyTheChosenProvidersKeyOpensTheScreen() {
        let settings = AppSettings.shared
        onPlan("transcription", full: false, paid: true)
        settings.openaiKey = "  \n"
        XCTAssertFalse(settings.screenContextOn, "blank")
        settings.cerebrasKey = "csk-test"
        XCTAssertFalse(settings.screenContextOn, "openai is chosen, cerebras has the key")
        XCTAssertFalse(settings.meetingsOn)
        settings.llmProvider = "cerebras"
        XCTAssertTrue(settings.screenContextOn)
        XCTAssertTrue(settings.meetingsOn, "a text key opens calls too")
        settings.llmProvider = "openai"
        XCTAssertFalse(settings.screenContextOn)
        settings.openaiKey = "sk-test"
        XCTAssertTrue(settings.screenContextOn)
    }

    func testTheChosenTranscriptionProvidersKeyOpensCallsOnly() {
        let settings = AppSettings.shared
        onPlan("transcription", full: false, paid: true)
        settings.groqKey = "gsk_test"
        XCTAssertTrue(settings.meetingsOn, "groq is chosen")
        XCTAssertFalse(settings.screenContextOn, "speech has no screen to send")
        settings.cloudTranscriptionProvider = "openai"
        XCTAssertFalse(settings.meetingsOn, "openai is chosen, groq has the key")
    }

    func testSwitchedOffStaysOffOnEveryPlan() {
        let settings = AppSettings.shared
        settings.screenContextEnabled = false
        settings.meetingRecordingEnabled = false
        onPlan("full", full: true, paid: true)
        XCTAssertFalse(settings.screenContextOn)
        XCTAssertFalse(settings.meetingsOn)
    }

    /// The screen's monitor follows what is in force: the user's switch may ask for the permission, a plan or a key
    /// coming back never does, and one that stays as it was does nothing.
    func testTheScreensMonitorFollowsWhatIsInForce() {
        var monitor = ScreenSwitch(inForce: true, choice: true)
        XCTAssertNil(monitor.step(inForce: true, choice: true))
        XCTAssertEqual(monitor.step(inForce: false, choice: true), .stop, "the plan ended it")
        XCTAssertNil(monitor.step(inForce: false, choice: true))
        XCTAssertEqual(monitor.step(inForce: true, choice: true), .start(ask: false), "the plan brought it back")
        XCTAssertEqual(monitor.step(inForce: false, choice: false), .stop)
        XCTAssertEqual(monitor.step(inForce: true, choice: true), .start(ask: true), "the user's switch")
        XCTAssertEqual(monitor.step(inForce: false, choice: false), .stop)
        XCTAssertNil(monitor.step(inForce: false, choice: true), "switched on while closed: nothing starts")
        XCTAssertEqual(monitor.step(inForce: true, choice: true), .start(ask: false))
    }

    /// On demand too: a voice question or the chat reads no screen.
    func testNothingReadsTheScreenOnDemandEither() async {
        onPlan("transcription", full: false, paid: true)
        let service = ScreenContextService()
        let snapshot = await service.captureNow()
        XCTAssertNil(snapshot)
        XCTAssertEqual(service.lastCaptureOutcome, .excluded)
    }

    /// Codex app review, P1 2 — a capture under way stops being allowed when the screen closes, or monitoring stopped.
    func testACaptureUnderWayEndsWhenTheScreenCloses() {
        onPlan("full", full: true, paid: true)
        let service = ScreenContextService()
        let epoch = service.captureEpoch
        XCTAssertTrue(service.permitsCapture(since: epoch, isCancelled: { false }))
        XCTAssertFalse(service.permitsCapture(since: epoch, isCancelled: { true }))
        onPlan("transcription", full: false, paid: true)
        XCTAssertFalse(service.permitsCapture(since: epoch, isCancelled: { false }), "the plan closed it")
        onPlan("full", full: true, paid: true)
        service.stopMonitoring()
        XCTAssertFalse(service.permitsCapture(since: epoch, isCancelled: { false }), "stopped meanwhile")
    }

    /// Codex app review, P1 3 — what reads the screen off the main actor asks the same, from a flag the main actor keeps.
    func testWhatReadsOffTheMainActorSeesTheSame() async {
        onPlan("transcription", full: false, paid: true)
        XCTAssertFalse(AppSettings.shared.screenContextOn)
        let closed = await Task.detached { ScreenAndCalls.screenIsOpenNow }.value
        XCTAssertFalse(closed)
        onPlan("full", full: true, paid: true)
        XCTAssertTrue(AppSettings.shared.screenContextOn)
        let open = await Task.detached { ScreenAndCalls.screenIsOpenNow }.value
        XCTAssertTrue(open)
    }

    /// Codex app re-check, P1 3 — the flag moves with the plan and the keys, at once, with nothing asked on the main actor.
    func testTheFlagMovesAtOnceWithThePlanAndTheKeys() async {
        onPlan("full", full: true, paid: true)
        XCTAssertTrue(ScreenAndCalls.screenIsOpenNow)
        onPlan("transcription", full: false, paid: true)
        XCTAssertFalse(ScreenAndCalls.screenIsOpenNow, "the plan moved")
        AppSettings.shared.cerebrasKey = "csk-test"
        XCTAssertFalse(ScreenAndCalls.screenIsOpenNow, "openai is chosen")
        AppSettings.shared.llmProvider = "cerebras"
        XCTAssertTrue(ScreenAndCalls.screenIsOpenNow, "the chosen provider's key, at once")
        AppSettings.shared.cerebrasKey = ""
        XCTAssertFalse(ScreenAndCalls.screenIsOpenNow, "its key removed")
        onPlan(nil, full: false, paid: false)
        XCTAssertTrue(ScreenAndCalls.screenIsOpenNow, "free")
    }

    /// Codex app review, P1 3, P1 4, P2 7 — where it must be asked again, or not asked at all.
    func testTheLateChecksAreThere() throws {
        let screen = try OnboardingWindowTests.codeLines(of: "Services/Screen/ScreenContextService.swift")
        let playback = try XCTUnwrap(screen.firstIndex { $0.contains("nonisolated static func permitsVisualPlayback") })
        XCTAssertTrue(screen[playback...(playback + 4)].contains { $0.contains("ScreenAndCalls.screenIsOpenNow") })
        let app = try OnboardingWindowTests.codeLines(of: "App/AppDelegate.swift")
        let countdown = try XCTUnwrap(app.firstIndex { $0.contains("func runCountdownAndStartRecording(") })
        let start = try XCTUnwrap(app[countdown...].firstIndex { $0.contains("meetingRecorder.start(manualMode: false)") })
        XCTAssertEqual(app[countdown..<start].filter { $0.contains("AppSettings.shared.meetingsOn") }.count, 2, "each second, and before the start")
        XCTAssertTrue(app.contains { $0.contains("meetingSwitch.step(") }, "only the user's switch asks for the permission")
    }

    /// Nothing that acts reads the bare switches: what is in force is asked everywhere.
    func testWhatActsAsksWhatIsInForce() throws {
        // Off the main actor, with the flag beside it (testTheLateChecksAreThere).
        let allowed = ["defaults.bool(forKey: \"screenContextEnabled\")"]
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for folder in ["App", "Services"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let url as URL in files where url.pathExtension == "swift" && url.lastPathComponent != "ScreenAndCalls.swift" {
                let code = try OnboardingWindowTests.codeLines(of: url.path.replacingOccurrences(of: root.path + "/", with: ""))
                for line in code where line.contains("screenContextEnabled") || line.contains("meetingRecordingEnabled") {
                    XCTAssertTrue(allowed.contains { line.contains($0) } || line.contains("choice:"), "\(url.lastPathComponent): \(line)")
                }
            }
        }
    }
}
