import XCTest
@testable import MetaWhisp

/// TASK-30 — owner, 2026-12-02: text goes where the user chose. A Pro user's text goes to the MetaWhisp server
/// unless they picked their own provider; a picked provider is used only with its key, and never stands in for
/// another; the model on this Mac only when no cloud route is set up.
final class TextRouteTests: XCTestCase {
    private let claude = OwnKeySetup(provider: .anthropic, key: "k", model: "claude-haiku-5-5")

    func testProWinsOverTheLocalModelAndAStoredKeyWhileProIsChosen() {
        XCTAssertEqual(TextRoute.decide(isPro: true, licenseKey: "lic", prefersPro: true, ownKey: claude, localReady: true),
                       .pro(licenseKey: "lic"))
    }

    func testAProUserWhoPickedClaudeGetsClaude() {
        XCTAssertEqual(TextRoute.decide(isPro: true, licenseKey: "lic", prefersPro: false, ownKey: claude, localReady: true),
                       .ownKey(claude))
    }

    /// A picked provider without its key sends nothing anywhere else: not to Pro, not to another provider.
    func testAPickedProviderWithoutAKeyFallsToTheMacOnly() {
        XCTAssertEqual(TextRoute.decide(isPro: true, licenseKey: "lic", prefersPro: false, ownKey: nil, localReady: true),
                       .local)
        XCTAssertEqual(TextRoute.decide(isPro: true, licenseKey: "lic", prefersPro: false, ownKey: nil, localReady: false),
                       .none)
    }

    func testAKeyWinsOverTheLocalModel() {
        XCTAssertEqual(TextRoute.decide(isPro: false, licenseKey: nil, prefersPro: true, ownKey: claude, localReady: true),
                       .ownKey(claude))
    }

    func testTheLocalModelOnlyWithoutACloud() {
        XCTAssertEqual(TextRoute.decide(isPro: false, licenseKey: nil, prefersPro: true, ownKey: nil, localReady: true),
                       .local)
        XCTAssertEqual(TextRoute.decide(isPro: false, licenseKey: nil, prefersPro: true, ownKey: nil, localReady: false),
                       .none)
    }

    /// Pro without a license key on this Mac cannot reach the server; a key the user stored still works.
    func testProWithoutALicenseKeyUsesTheStoredKey() {
        XCTAssertEqual(TextRoute.decide(isPro: true, licenseKey: nil, prefersPro: true, ownKey: claude, localReady: false),
                       .ownKey(claude))
        XCTAssertEqual(TextRoute.decide(isPro: true, licenseKey: "", prefersPro: true, ownKey: claude, localReady: false),
                       .pro(licenseKey: ""))
    }

    func testEachRouteHasItsLimit() {
        XCTAssertEqual(TextRoute.local.unitLimit, 6_000)
        XCTAssertEqual(TextRoute.pro(licenseKey: "k").unitLimit, 128_000)
        XCTAssertEqual(TextRoute.ownKey(claude).unitLimit, 20_000)
    }

    /// The log names the route, never a key.
    func testTheLogNameCarriesNoKey() {
        XCTAssertEqual(TextRoute.pro(licenseKey: "secret-license").name, "pro")
        XCTAssertEqual(TextRoute.ownKey(OwnKeySetup(provider: .openrouter, key: "secret-key", model: "m")).name,
                       "own-key OpenRouter (m)")
        XCTAssertEqual(TextRoute.local.name, "local")
        XCTAssertEqual(TextRoute.none.name, "none")
    }

    /// The live hints pick by what each route can do now, by the same rule.
    func testTheKindRuleIsTheSameRule() {
        XCTAssertEqual(TextRoute.kind(proAvailable: true, prefersPro: true, ownKeyAvailable: true, localAvailable: true), .pro)
        XCTAssertEqual(TextRoute.kind(proAvailable: true, prefersPro: false, ownKeyAvailable: true, localAvailable: true), .ownKey)
        XCTAssertEqual(TextRoute.kind(proAvailable: true, prefersPro: false, ownKeyAvailable: false, localAvailable: true), .local)
        XCTAssertEqual(TextRoute.kind(proAvailable: false, prefersPro: true, ownKeyAvailable: false, localAvailable: false), .none)
    }

    /// The proxy gives 128,000 units only to these two exact ids.
    @MainActor
    func testTheServiceIdsAreTheOnesTheProxyKnows() {
        XCTAssertEqual(TaskExtractor.llmServiceId, "TaskExtractor")
        XCTAssertEqual(MemoryExtractor.llmServiceId, "MemoryExtractor")
    }

    func testTheProRequestCarriesTheWholePromptAndTheDeadline() throws {
        let user = String(repeating: "We agreed to ship on Friday. ", count: 1_600)   // 46,400 units
        let request = try TextRoute.proAdviceRequest(system: "SYSTEM", user: user, licenseKey: "key-1",
                                                           tier: .medium, serviceId: "TaskExtractor")
        XCTAssertEqual(request.url?.absoluteString, "https://api.metawhisp.com/api/pro/advice")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer key-1")
        XCTAssertEqual(request.timeoutInterval, 60)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["user"] as? String, user)
        XCTAssertEqual(body["system"] as? String, "SYSTEM")
        XCTAssertEqual(body["service_id"] as? String, "TaskExtractor")
        XCTAssertEqual(body["tier"] as? String, "medium")
        XCTAssertEqual(body["deadline_ms"] as? Int, 55_000)
    }
}
