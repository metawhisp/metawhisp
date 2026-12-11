import XCTest
@testable import MetaWhisp

/// A screen hint is a paid model request, and the run budget is only a budget
/// if every such request is reserved first. `HintRunScheduler` owns when a run
/// may start; the run itself must take its reservation right before it asks the
/// model, and only there. This scans the SOURCE of the hint service, because the
/// service reaches the app's singletons and cannot be built in a test.
final class HintRunBudgetGuardTests: XCTestCase {
    private var repoRoot: URL {
        // …/Tests/MetaWhispTests/Guards/HintRunBudgetGuardTests.swift → repo root
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// The service's code lines, comments stripped.
    private func serviceCode() throws -> [String] {
        let file = repoRoot.appendingPathComponent("Services/Intelligence/ProactiveContextService.swift")
        return try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            .map { line in line.range(of: "//").map { String(line[..<$0.lowerBound]) } ?? line }
    }

    private func lines(containing needle: String, in code: [String]) -> [Int] {
        code.indices.filter { code[$0].contains(needle) }
    }

    /// One reservation, and it comes before the one model request.
    func testTheRunReservesOnceRightBeforeTheModelRequest() throws {
        let code = try serviceCode()
        let reserves = lines(containing: "ticket.reserve()", in: code)
        let requests = lines(containing: "assistant.evaluate(", in: code)
        XCTAssertEqual(reserves.count, 1, "exactly one reservation site")
        XCTAssertEqual(requests.count, 1, "exactly one model request site")
        guard let reserve = reserves.first, let request = requests.first else { return }
        XCTAssertLessThan(reserve, request, "the reservation precedes the request")
        // Nothing between them may end the run without the request: a return
        // there would spend the budget on a run that never asked the model.
        let between = code[(reserve + 1)..<request].filter { $0.contains("return") }
        XCTAssertEqual(between.count, 1, "only the refusal's own return sits between them")
    }

    /// The old per-screen queue is gone: a run starts only through the scheduler.
    func testRunsStartOnlyThroughTheScheduler() throws {
        let code = try serviceCode()
        XCTAssertEqual(lines(containing: "ScreenAgentRunQueue", in: code), [],
                       "the per-screen queue started a paid run for every saved screen")
        XCTAssertEqual(lines(containing: "scheduler.note(", in: code).count, 1)
        XCTAssertEqual(lines(containing: "scheduler.invalidate()", in: code).count, 1,
                       "deleting history cancels a pending dwell")
    }

    /// The journal names the trigger the run actually had.
    func testTheJournalNamesTheDwellTrigger() throws {
        let code = try serviceCode()
        XCTAssertEqual(lines(containing: "trigger: \"visitDwell\"", in: code).count, 1)
        XCTAssertEqual(lines(containing: "trigger: \"contextAccepted\"", in: code), [])
    }

    /// The run's vision request is counted on the run's own tally, which the
    /// journal records: the client says when a frame actually left.
    func testTheVisionRequestIsCountedOnTheRunsTally() throws {
        let code = try serviceCode()
        XCTAssertEqual(lines(containing: "analyzeCurrentFrame(", in: code).count, 1)
        XCTAssertEqual(lines(containing: "requestSent: { runTally.visionModelCallCount += 1 }", in: code).count, 1)
    }

    /// Sleep and wake are applied inside the main-queue observer itself, never
    /// through a queued task: a task queued before capture stopped would run
    /// after `stopMonitoring` reset presence and removed the wake observers,
    /// and its sleep would then never be released.
    func testSleepAndWakeAreAppliedSynchronously() throws {
        let file = repoRoot.appendingPathComponent("Services/Screen/ScreenContextService.swift")
        let code = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
        let handlers = lines(containing: "sleepChanged(sleeper, asleep: asleep)", in: code)
        XCTAssertEqual(handlers.count, 1)
        for line in handlers {
            XCTAssertTrue(code[line].contains("MainActor.assumeIsolated"), code[line])
            XCTAssertFalse(code[line].contains("Task"), code[line])
        }
    }
}

