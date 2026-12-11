import XCTest
@testable import MetaWhisp

/// TASK-26 — the plan a license carries, as the server names it, and what each opens. Transcription ($5) is cloud
/// dictation only; Full ($15) and legacy Pro (subscriptions bought before the change) open every paid feature; no
/// active license is Free. A restored license from before the change has plan "pro" or none: it stays legacy Pro, so
/// nobody who paid loses anything on update.
final class LicensePlanTests: XCTestCase {

    func test_serverPlanNames_mapToPlans() {
        XCTAssertEqual(LicensePlan(serverPlan: "transcription", active: true), .transcription)
        XCTAssertEqual(LicensePlan(serverPlan: "full", active: true), .full)
        XCTAssertEqual(LicensePlan(serverPlan: "pro", active: true), .legacy)
    }

    /// Codex app review 2, P1 — the server names legacy Pro "pro" in its session answer and "legacy" in its usage answer
    /// (SPEC: `free|transcription|full|legacy`); both are legacy Pro. "free" is no paid plan, never the $5 one.
    func test_theUsageAnswersNames_mapToTheSamePlans() {
        XCTAssertEqual(LicensePlan(serverPlan: "legacy", active: true), .legacy)
        XCTAssertEqual(LicensePlan(serverPlan: "free", active: true), .free)
    }

    func test_anActiveLicenseFromBeforeThePlans_isLegacyPro() {
        XCTAssertEqual(LicensePlan(serverPlan: nil, active: true), .legacy)
        XCTAssertEqual(LicensePlan(serverPlan: "", active: true), .legacy)
    }

    func test_aPlanNameThisAppDoesNotKnow_opensOnlyCloudDictation() {
        // The server decides every paid request; the app shows no more than the least paid plan for a name it lacks.
        XCTAssertEqual(LicensePlan(serverPlan: "ultra", active: true), .transcription)
    }

    func test_noActiveLicense_isFree_whateverItsPlan() {
        for name in ["transcription", "full", "pro", nil] {
            XCTAssertEqual(LicensePlan(serverPlan: name, active: false), .free, String(describing: name))
        }
    }

    /// The cloud engine sends a dictation (metered) through the Pro proxy on any paid plan, and a meeting's audio
    /// (count_usage=false) only with every paid feature — the server refuses Transcription's meeting audio anyway.
    func test_cloudEngine_usesTheProxyForWhatThePlanOpens() {
        XCTAssertEqual([LicensePlan.free, .transcription, .full, .legacy].map { CloudWhisperEngine.proxyAllowed(plan: $0, countUsage: true) },
                       [false, true, true, true])
        XCTAssertEqual([LicensePlan.free, .transcription, .full, .legacy].map { CloudWhisperEngine.proxyAllowed(plan: $0, countUsage: false) },
                       [false, false, true, true])
    }

    func test_whatEachPlanOpens() {
        XCTAssertEqual([LicensePlan.free, .transcription, .full, .legacy].map(\.cloudDictation), [false, true, true, true])
        XCTAssertEqual([LicensePlan.free, .transcription, .full, .legacy].map(\.fullAccess), [false, false, true, true])
    }

    /// Codex app review 1, P1 4 — a paid AI route takes the key of a plan that has AI: $15 or legacy Pro. A $5 key would
    /// be refused by the server, and the feature would say it could not answer instead of taking the user's own key or
    /// the model on this Mac.
    @MainActor
    func test_paidAIRoutesTakeOnlyAKeyWithAI() {
        XCTAssertNil(LicenseService.aiKey(plan: .transcription, key: "KEY"))
        XCTAssertNil(LicenseService.aiKey(plan: .free, key: "KEY"))
        XCTAssertEqual(LicenseService.aiKey(plan: .full, key: "KEY"), "KEY")
        XCTAssertEqual(LicenseService.aiKey(plan: .legacy, key: "KEY"), "KEY")
        XCTAssertNil(LicenseService.aiKey(plan: .full, key: ""))
        XCTAssertNil(LicenseService.aiKey(plan: .full, key: nil))
    }

    /// The same, where the app hands a key to an AI client: never the bare license key.
    func test_noAIClientIsHandedTheBareLicenseKey() throws {
        for path in ["App/AppDelegate.swift", "Services/Intelligence/AdviceService.swift",
                     "Services/Intelligence/MeetingCoachService.swift", "Services/Intelligence/ProactiveContextService.swift",
                     "Services/TTS/TTSService.swift"] {
            let code = try OnboardingWindowTests.codeLines(of: path)
            XCTAssertFalse(code.contains { $0.contains("{ LicenseService.shared.licenseKey }") }, path)
            XCTAssertFalse(code.contains { $0.contains("guard let") && $0.contains("= LicenseService.shared.licenseKey") }, path)
        }
    }
}
