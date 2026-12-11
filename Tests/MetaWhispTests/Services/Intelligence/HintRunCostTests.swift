import XCTest
@testable import MetaWhisp

/// What a screen-hint run cost, counted where the requests are made.
///
/// The tally a run writes to its metrics row counted the investigator's tool
/// turns and nothing else: the single-pass text request and the vision request
/// were paid for and never counted, so the journal could not say what a run
/// cost. Every attempted request is counted now, a failed one included.
@MainActor
final class HintRunCostTests: XCTestCase {

    private let noAdvice = #"{"outcome":"no_advice","reason":"nothing notable"}"#

    private func assistant(advice: @escaping @MainActor (String, String, String) async throws -> String)
        -> InsightAssistantService {
        let assistant = InsightAssistantService()
        assistant.adviceRequest = advice
        return assistant
    }

    func testTheSingleTextRequestIsCounted() async {
        var asked = 0
        let a = assistant { _, _, _ in asked += 1; return self.noAdvice }
        _ = await a.evaluate(appName: "Mail", windowTitle: "Inbox", ocr: "Lunch on Friday?",
                             licenseKey: "test-key", context: InsightContextPack())
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(a.tally.textModelCallCount, 1, "a request that was made is counted")
        XCTAssertEqual(a.tally.toolTurnCount, 0)
    }

    func testAFailedTextRequestIsStillCounted() async {
        struct Down: Error {}
        let a = assistant { _, _, _ in throw Down() }
        _ = await a.evaluate(appName: "Mail", windowTitle: "Inbox", ocr: "Lunch on Friday?",
                             licenseKey: "test-key", context: InsightContextPack())
        XCTAssertEqual(a.tally.textModelCallCount, 1, "an attempt is paid for whether or not it answers")
    }

    func testEachRunStartsItsOwnCount() async {
        let a = assistant { _, _, _ in self.noAdvice }
        for _ in 0..<2 {
            _ = await a.evaluate(appName: "Mail", windowTitle: "Inbox", ocr: "Lunch on Friday?",
                                 licenseKey: "test-key", context: InsightContextPack())
        }
        XCTAssertEqual(a.tally.textModelCallCount, 1)
    }
}
