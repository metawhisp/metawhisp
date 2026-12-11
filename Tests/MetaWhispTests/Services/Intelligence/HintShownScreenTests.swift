import XCTest
@testable import MetaWhisp

/// What a hint call shows the model about the screen is exactly what the
/// director lets it cite, and every part of the request has a size.
///
/// The prompt carried the window title and the first 1,500 characters of the
/// screen's text, while the director grounded claims against the whole text
/// and never the title. A number past the cap the model could only have
/// invented passed as grounded; a file name shown only in the title could not
/// ground a true claim (Codex, review of iteration 2). And the app name, the
/// title and the earlier cards went into the request at any length.
@MainActor
final class HintShownScreenTests: XCTestCase {

    private let pastTheCap = String(repeating: "routine text ", count: 130) + "73"

    private func decide(_ headline: String, _ body: String, title: String?, ocr: String)
        -> ScreenAgentDirector.Decision {
        let shown = InsightPrompts.shownScreen(windowTitle: title, ocr: ocr)
        let (evidence, ids) = ScreenAgentCandidateAdapter.evidence(contextID: UUID(), ocrText: shown)
        let claim = ExtractedInsight(body: body, headline: headline, reasoning: nil,
                                     category: "other", sourceApp: "Numbers", confidence: 0.9)
        let candidate = ScreenAgentCandidateAdapter.candidate(from: claim, citing: ids)
        return ScreenAgentDirector.decide(candidates: [candidate], evidence: evidence,
                                          screenText: ocr, recentHeadlines: [])
    }

    func testTheGroundingTextIsTheScreenTheModelWasShown() {
        let shown = InsightPrompts.shownScreen(windowTitle: "Q4 forecast v7.numbers", ocr: pastTheCap)
        XCTAssertTrue(shown.contains("Q4 forecast v7.numbers"), "the title is shown, so it is citable")
        XCTAssertFalse(shown.contains("73"), "text past the cap was never shown")
        let prompt = InsightPrompts.buildUserPrompt(appName: "Numbers", windowTitle: "Q4 forecast v7.numbers",
                                                    ocr: pastTheCap, previousInsights: [])
        for line in shown.split(separator: "\n") {
            XCTAssertTrue(prompt.contains(line), "every line the director may cite is in the prompt")
        }
    }

    func testAClaimRestingOnTextPastTheCapIsNotGrounded() {
        XCTAssertEqual(decide("Reserve 73 for the launch contingency",
                              "Put 73 aside for the launch contingency before the board review.",
                              title: "Budget", ocr: pastTheCap),
                       .silence(.ungrounded))
    }

    func testAClaimOnAnIdentifierShownOnlyInTheTitleIsGrounded() {
        let decision = decide("INV-2291 to Acme is past due",
                              "Pay INV-2291 today or Acme adds the late fee on the next statement.",
                              title: "INV-2291 — Acme", ocr: "Total due 4,800 EUR. Due date passed.")
        guard case .item = decision else {
            return XCTFail("the identifier is in the title the model was shown: \(decision)")
        }
    }

    /// Every variable part of the request has a size, so the request has one.
    func testEveryVariablePartOfTheRequestIsBounded() {
        let huge = String(repeating: "w", count: 10_000)
        var pack = InsightContextPack()
        pack.tasks = (0..<40).map { .init(id: "t-\($0)", text: huge) }
        pack.pastScreens = (0..<40).map { .init(id: "s-\($0)", text: huge) }
        let prompt = InsightPrompts.buildUserPrompt(
            appName: huge, windowTitle: huge, ocr: huge,
            previousInsights: Array(repeating: huge, count: 40), context: pack)
        XCTAssertLessThanOrEqual(prompt.count, InsightPrompts.maxHintUserPromptChars)
        XCTAssertFalse(prompt.contains(String(repeating: "w", count: InsightPrompts.maxOCRChars + 1)),
                       "no single field runs past the largest cap")
    }

    /// A Swift Character can hold any number of combining marks: "a" plus
    /// 100,000 accents is ONE character and 200,000 bytes, so a cap counted in
    /// characters bounded nothing (Codex, re-review 2). The caps count unicode
    /// scalars, each at most four bytes, so the request has a size in bytes.
    func testCombiningMarksCannotGrowTheRequest() throws {
        let marks = "Budget a" + String(repeating: "\u{0301}", count: 100_000)
        var pack = InsightContextPack()
        pack.tasks = [.init(id: "t-1a2b3c4d", text: InsightContextPack.clip(marks))]
        pack.pastScreens = [.init(id: "s-1a2b3c4d", text: marks)]
        let prompt = InsightPrompts.buildUserPrompt(
            appName: marks, windowTitle: marks, ocr: marks,
            previousInsights: Array(repeating: marks, count: 40), context: pack)
        XCTAssertLessThanOrEqual(prompt.unicodeScalars.count, InsightPrompts.maxHintUserPromptChars)
        let body = try InsightAssistantService.adviceRequestBody(system: InsightPrompts.hintSystemPrompt,
                                                                 user: prompt)
        // JSON can write one scalar as at most a six-byte escape.
        XCTAssertLessThanOrEqual(body.count, InsightPrompts.hintSystemPrompt.utf8.count * 6
                                 + InsightPrompts.maxHintUserPromptChars * 6 + 200)
        let shown = InsightPrompts.shownScreen(windowTitle: marks, ocr: marks)
        XCTAssertLessThanOrEqual(shown.unicodeScalars.count,
                                 InsightPrompts.maxWindowTitleChars + InsightPrompts.maxOCRChars + 1)
        for line in shown.split(separator: "\n") {
            XCTAssertTrue(prompt.contains(line), "the director still cites only what the prompt shows")
        }
    }
}
