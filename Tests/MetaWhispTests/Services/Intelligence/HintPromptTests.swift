import CryptoKit
import XCTest
@testable import MetaWhisp

/// The one call of a hint run: the investigation's decision policy, word for
/// word, without its tool workflow — the user's own records and earlier
/// screens are already in the message — and a request that is the same bytes
/// every time for the same inputs.
final class HintPromptTests: XCTestCase {

    /// The kept policy, frozen. The SHA-256 is of the decision policy as it
    /// stood in the investigation prompt before that prompt was removed
    /// (46cb452, InsightPrompts.swift lines 36-73, dedented): first and last
    /// sentence alone stayed green with every rule in between deleted.
    func testTheDecisionPolicyIsTheInvestigationsWordForWord() {
        let policy = InsightPrompts.hintDecisionPolicy
        let digest = SHA256.hash(data: Data(policy.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, "d5444c1f6aa404b9aab23d2b33be589cfae50b15fd5ec67957f38cb3068b53ad")
        XCTAssertTrue(InsightPrompts.hintSystemPrompt.contains(policy))
    }

    func testTheHintPromptHasNoToolWorkflow() {
        let prompt = InsightPrompts.hintSystemPrompt
        for word in ["search_screen_history", "get_screen_text", "WORKFLOW", "MANDATORY", "search_tasks"] {
            XCTAssertFalse(prompt.contains(word), word)
        }
    }

    /// The answer is parsed by the same parser as before.
    func testTheHintPromptAsksForTheParsedShapes() {
        let prompt = InsightPrompts.hintSystemPrompt
        XCTAssertTrue(prompt.contains(#""tool": "provide_advice""#))
        XCTAssertTrue(prompt.contains(#""tool": "no_advice""#))
    }

    /// Without the relevance gate in front of it, the single call spoke on
    /// other people's promises and on the user's own finished actions (live
    /// acceptance 2026-12-07: 7 false speaks in 12 such cases). Whose fact it
    /// is gets decided before anything is said, and the call is not told its
    /// goal is to impress.
    func testTheHintPromptDecidesWhoseFactItIsBeforeSpeaking() {
        let prompt = InsightPrompts.hintSystemPrompt
        XCTAssertTrue(prompt.contains("WHOSE IS IT"))
        XCTAssertFalse(prompt.contains("IMPRESS"))
        let policyEnd = prompt.range(of: InsightPrompts.hintDecisionPolicy)?.upperBound
        let rule = prompt.range(of: "WHOSE IS IT")?.lowerBound
        XCTAssertNotNil(policyEnd)
        XCTAssertNotNil(rule)
        if let policyEnd, let rule { XCTAssertGreaterThan(rule, policyEnd, "after the kept policy") }
    }

    func testTheHintPromptIsSignedOnItsOwn() {
        XCTAssertTrue(ScreenAgentPrompts.insightHint.version.hasPrefix("insight-hint.v2+"))
        XCTAssertNotEqual(ScreenAgentPrompts.insightHint.version, ScreenAgentPrompts.task.version)
        XCTAssertNotEqual(ScreenAgentPrompts.insightHint.version, ScreenAgentPrompts.work.version)
    }

    /// Two requests for the same inputs are the same bytes: keys in a fixed
    /// order, nothing that changes by itself between calls.
    func testTheRequestIsTheSameBytesEachTime() throws {
        let user = InsightPrompts.buildUserPrompt(
            appName: "Slack", windowTitle: "#launch", ocr: "Anna: deck?",
            previousInsights: ["Earlier card"])
        let first = try InsightAssistantService.adviceRequestBody(system: InsightPrompts.hintSystemPrompt, user: user)
        let second = try InsightAssistantService.adviceRequestBody(system: InsightPrompts.hintSystemPrompt, user: user)
        XCTAssertEqual(first, second)
        let small = try InsightAssistantService.adviceRequestBody(system: "S", user: "U")
        XCTAssertEqual(String(decoding: small, as: UTF8.self),
                       #"{"service_id":"InsightAssistantService","system":"S","tier":"medium","user":"U"}"#)
    }
}
