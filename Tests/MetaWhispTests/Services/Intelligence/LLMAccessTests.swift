import XCTest
@testable import MetaWhisp

/// LLM-access reminder bar gate (ITER-047 Element B, updated by ITER-051
/// F1.5). Pins the truth table so the bar shows/hides correctly. Since F1.5
/// the Chat gate matches the generic one: a ready local model unlocks
/// MetaChat via the text agentic loop. TASK-30 — both read the one route.
final class LLMAccessTests: XCTestCase {
    private let setup = OwnKeySetup(provider: .anthropic, key: "k", model: "m")

    // MARK: - Generic gate (Tasks / Memories)

    func testGenericGateBlocksWhenNothingConfigured() {
        XCTAssertFalse(LLMAccess.has(route: .none))
    }

    func testGenericGateOpensOnAnySource() {
        XCTAssertTrue(LLMAccess.has(route: .ownKey(setup)), "a key grants access")
        XCTAssertTrue(LLMAccess.has(route: .pro(licenseKey: "lic")), "Pro grants access")
        XCTAssertTrue(LLMAccess.has(route: .local), "ready local LLM grants access")
    }

    /// A Pro user who picked their own provider and has no key for it has nowhere to send text.
    func testAPickedProviderWithoutItsKeyGivesNoAccess() {
        let route = TextRoute.decide(isPro: true, licenseKey: "lic", prefersPro: false, ownKey: nil, localReady: false)
        XCTAssertFalse(LLMAccess.has(route: route))
        XCTAssertFalse(LLMAccess.hasForChat(route: route))
    }

    // MARK: - Chat gate (ITER-051 F1.5 — local model included)

    func testChatGateTruthTable() {
        XCTAssertFalse(LLMAccess.hasForChat(route: .none))
        XCTAssertTrue(LLMAccess.hasForChat(route: .ownKey(setup)))
        XCTAssertTrue(LLMAccess.hasForChat(route: .pro(licenseKey: "lic")))
        XCTAssertTrue(LLMAccess.hasForChat(route: .local),
                      "F1.5: ready local model unlocks MetaChat (text agentic loop)")
    }
}
