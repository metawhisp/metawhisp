import XCTest
@testable import MetaWhisp

/// The bounded look into the user's own store.
///
/// The investigator could already search screen history; what it could not do
/// was connect the screen to what the product knows about the user — an open
/// task, a saved requirement — and anything it claimed from memory was silenced
/// as ungrounded because the evidence allowlist never saw the source. The pack
/// the model is shown is that source now.
@MainActor
final class ScreenAgentRetrievalTests: XCTestCase {

    /// The end-to-end point: a claim naming the stored requirement is grounded
    /// once the record is in evidence — and silenced without it.
    func testARetrievedRequirementGroundsTheClaim() {
        let screen = "Team plan $49/mo — SSO available on Enterprise only"
        var pack = InsightContextPack()
        pack.stated = [.init(id: "m0", text: "requirement: SSO mandatory, budget under $50/mo")]

        let (with, idsWith) = ScreenAgentCandidateAdapter.evidence(
            contextID: UUID(), ocrText: screen, pack: pack)
        var candidate = ScreenAgentCandidateAdapter.candidate(
            from: ExtractedInsight(
                body: "You required SSO under $50 — this $49 plan has SSO only on Enterprise",
                headline: "Plan at $49 lacks the SSO you required",
                reasoning: nil, category: "other", sourceApp: "Safari", confidence: 0.9),
            citing: idsWith)
        guard case .item = ScreenAgentDirector.decide(
            candidates: [candidate], evidence: with, screenText: screen, recentHeadlines: [])
        else { return XCTFail("with the requirement in evidence, the claim is grounded") }

        // Without the record the same claim must fail: "$50" exists nowhere.
        let (without, idsWithout) = ScreenAgentCandidateAdapter.evidence(
            contextID: UUID(), ocrText: screen)
        candidate.citedEvidenceIDs = idsWithout
        XCTAssertEqual(
            ScreenAgentDirector.decide(candidates: [candidate], evidence: without,
                                       screenText: screen, recentHeadlines: []),
            .silence(.ungrounded),
            "a claim citing a requirement the model was never shown is an invented requirement")
    }
}
