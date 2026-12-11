import XCTest
@testable import MetaWhisp

/// A hint run is one text request.
///
/// It used to be three paid things in a row: a relevance-gate call, then up to
/// five rounds of tool calls through the user's history, then a single-pass
/// call when there was no history. The gate and the loop are gone; what the
/// model needs is already in the message, so the run makes one request and
/// counts it.
@MainActor
final class HintSingleCallTests: XCTestCase {

    private let advice = #"{"tool":"provide_advice","advice":"Send the deck to Anna before 16:00","headline":"Deck for Anna","reasoning":"she asked by 16:00","category":"other","source_app":"Slack","confidence":0.9}"#
    private let noAdvice = #"{"tool":"no_advice","context_summary":"nothing notable"}"#

    /// What the assistant was asked, and what it answers.
    @MainActor
    final class Recorder {
        var asked: [(system: String, user: String)] = []
        var reply: String = ""
        var failure: Error?
    }

    private struct Down: Error {}

    private func makeAssistant(_ recorder: Recorder) -> InsightAssistantService {
        let assistant = InsightAssistantService()
        assistant.adviceRequest = { system, user, _ in
            recorder.asked.append((system: system, user: user))
            if let failure = recorder.failure { throw failure }
            return recorder.reply
        }
        return assistant
    }

    private func pack() -> InsightContextPack {
        var pack = InsightContextPack()
        pack.tasks = [.init(id: "t-1a2b3c4d", text: "Send the launch deck to Anna")]
        return pack
    }

    private func evaluate(_ assistant: InsightAssistantService,
                          ocr: String = "Anna: did you see my message?") async
        -> InsightAssistantService.Evaluation? {
        await assistant.evaluate(appName: "Slack", windowTitle: "#launch", ocr: ocr,
                                 licenseKey: "test-key", context: pack())
    }

    // MARK: - one request

    func testTheRunMakesExactlyOneRequestWithTheHintPrompt() async {
        let recorder = Recorder()
        recorder.reply = advice
        let assistant = makeAssistant(recorder)

        _ = await evaluate(assistant)

        XCTAssertEqual(recorder.asked.count, 1, "no gate call, no tool round, one request")
        XCTAssertEqual(recorder.asked.first?.system, InsightPrompts.hintSystemPrompt)
        let user = recorder.asked.first?.user ?? ""
        XCTAssertTrue(user.contains("[t-1a2b3c4d] Send the launch deck to Anna"),
                      "the pack is in the message, under the id the model must cite")
        XCTAssertFalse(user.contains("ACTIVITY SUMMARY"),
                       "a hint has no activity summary — there is no such block any more")
    }

    /// The screen itself is still capped: the pack made the message longer, so
    /// the OCR cap is what keeps a run's prompt bounded.
    func testTheScreenTextIsStillCapped() async {
        let recorder = Recorder()
        recorder.reply = noAdvice
        let assistant = makeAssistant(recorder)

        _ = await evaluate(assistant, ocr: String(repeating: "a", count: 1500)
                            + String(repeating: "Z", count: 3500))

        XCTAssertFalse(recorder.asked.first?.user.contains("Z") ?? true,
                       "nothing past the 1,500-char cap reaches the model")
    }

    // MARK: - what a run costs

    func testNoGateAndNoToolTurnsAreRecorded() async {
        for reply in [advice, noAdvice] {
            let recorder = Recorder()
            recorder.reply = reply
            let assistant = makeAssistant(recorder)

            _ = await evaluate(assistant)

            XCTAssertEqual(assistant.tally.gateOutcome, .notRun, "there is no gate")
            XCTAssertEqual(assistant.tally.toolTurnCount, 0, "there is no tool loop")
            XCTAssertEqual(assistant.tally.textModelCallCount, 1, "one request, counted")
        }
    }

    func testTheAdviceCarriesTheHintPromptsVersion() async {
        let recorder = Recorder()
        recorder.reply = advice
        let assistant = makeAssistant(recorder)

        let evaluation = await evaluate(assistant)

        XCTAssertEqual(evaluation?.promptVersion, ScreenAgentPrompts.insightHint.version)
    }

    // MARK: - repeats

    private func seeded(_ recorder: Recorder, with body: String) -> InsightAssistantService {
        let assistant = makeAssistant(recorder)
        assistant.seedDedup(from: [ExtractedInsight(body: body, headline: nil, reasoning: nil,
                                                    category: "other", sourceApp: "Slack",
                                                    confidence: 0.9)])
        return assistant
    }

    /// Without the gate, a repeat is stopped after the model and nowhere else:
    /// a card equal to a recent one comes back as nothing.
    func testACardEqualToARecentOneIsDropped() async {
        let recorder = Recorder()
        recorder.reply = advice
        let assistant = seeded(recorder, with: "Send the deck to Anna before 16:00")

        let evaluation = await evaluate(assistant)

        XCTAssertNil(evaluation)
        XCTAssertEqual(recorder.asked.count, 1, "the request was still made and paid for")
    }

    /// The pair to the test above: a new card is not taken for a repeat.
    func testANewCardIsKeptBesideARecentOne() async {
        let recorder = Recorder()
        recorder.reply = advice
        let assistant = seeded(recorder, with: "The invoice total on screen is $120 more than the order")

        let evaluation = await evaluate(assistant)

        XCTAssertEqual(evaluation?.insight.body, "Send the deck to Anna before 16:00")
    }

    /// An attempt is paid for whether or not it answers.
    func testAFailedRequestCostsOneCallAndReturnsNothing() async {
        let recorder = Recorder()
        recorder.failure = Down()
        let assistant = makeAssistant(recorder)

        let evaluation = await evaluate(assistant)

        XCTAssertNil(evaluation)
        XCTAssertEqual(assistant.tally.textModelCallCount, 1)
        XCTAssertEqual(assistant.tally.gateOutcome, .notRun)
        XCTAssertEqual(assistant.tally.toolTurnCount, 0)
    }
}
