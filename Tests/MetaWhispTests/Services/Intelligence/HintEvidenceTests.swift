import XCTest
@testable import MetaWhisp

/// One evidence contract for a hint run: the bounded pack the model is shown
/// is exactly what the director accepts as grounds, on both of its passes.
///
/// The vision pass used to rebuild its evidence without what the text pass had
/// been given, so a claim resting on the user's own task died as "ungrounded"
/// the moment it also needed the frame looked at.
@MainActor
final class HintEvidenceTests: XCTestCase {

    private let screen = "Slack #launch — Anna: did you see my message?"

    private func pack(withEarlierScreen: Bool = true) -> InsightContextPack {
        var pack = InsightContextPack()
        pack.tasks = [.init(id: "t-1a2b3c4d", text: "Send the launch deck to Anna")]
        if withEarlierScreen {
            pack.pastScreens = [.init(id: "s-5e6f7a8b",
                                      text: "Slack — #launch: Anna: please send the launch deck by Friday 15:00")]
        }
        return pack
    }

    private func insight(_ headline: String, _ body: String) -> ExtractedInsight {
        ExtractedInsight(body: body, headline: headline, reasoning: nil,
                         category: "other", sourceApp: "Slack", confidence: 0.9)
    }

    private var deadlineClaim: ExtractedInsight {
        insight("Launch deck for Anna is due Friday 15:00",
                "Anna asked for the launch deck by Friday 15:00, and it is still on your list.")
    }

    private func decide(_ claim: ExtractedInsight, pack: InsightContextPack,
                        facts: [ScreenAgentVisionResponse.VisualFact] = []) -> ScreenAgentDirector.Decision {
        let (evidence, ids) = ScreenAgentCandidateAdapter.evidence(
            contextID: UUID(), ocrText: screen, pack: pack, visualFacts: facts)
        let candidate = ScreenAgentCandidateAdapter.candidate(from: claim, citing: ids)
        return ScreenAgentDirector.decide(candidates: [candidate], evidence: evidence,
                                          screenText: screen, recentHeadlines: [])
    }

    func testAClaimGroundedInAnEarlierScreenPasses() {
        guard case .item = decide(deadlineClaim, pack: pack()) else {
            return XCTFail("the deadline is in an earlier screen the model was shown")
        }
    }

    func testTheSameClaimWithNothingBehindItIsSilenced() {
        XCTAssertEqual(decide(deadlineClaim, pack: pack(withEarlierScreen: false)), .silence(.ungrounded))
    }

    func testTheFramesFactsDoNotDisplaceThePack() {
        let facts = [ScreenAgentVisionResponse.VisualFact(evidenceID: "v0",
                                                          statement: "The message box is empty")]
        let (_, ids) = ScreenAgentCandidateAdapter.evidence(
            contextID: UUID(), ocrText: screen, pack: pack(), visualFacts: facts)
        XCTAssertTrue(ids.contains("t-1a2b3c4d"))
        XCTAssertTrue(ids.contains("s-5e6f7a8b"))
        XCTAssertTrue(ids.contains("v0"))
        guard case .item = decide(deadlineClaim, pack: pack(), facts: facts) else {
            return XCTFail("retrieval and vision together still ground the claim")
        }
    }

    func testAnAnchorNoSnippetCarriesIsRejected() {
        let invented = insight("Launch deck for Anna is due Thursday 11:00",
                               "Anna asked for the launch deck by Thursday 11:00, and it is still on your list.")
        XCTAssertEqual(decide(invented, pack: pack()), .silence(.ungrounded))
    }

    /// The model is shown the earlier screens, each with the id it must cite.
    func testThePromptShowsEarlierScreensWithTheirIDs() {
        let block = pack().promptBlock()
        XCTAssertTrue(block.contains("[s-5e6f7a8b] Slack — #launch: Anna: please send the launch deck by Friday 15:00"))
        XCTAssertTrue(pack().allEntries.map(\.id).contains("s-5e6f7a8b"), "what is shown is citable")
    }
}
