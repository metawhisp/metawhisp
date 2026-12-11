import XCTest
@testable import MetaWhisp

/// The hint path is one lookup, one request, one pack.
///
/// A hint used to be a relevance-gate call, then up to five rounds of tool
/// calls through the user's own history, then a single pass — and the second
/// director pass rebuilt its evidence without what the first one had been
/// shown. This scans the SOURCE of the hint service, because the service
/// reaches the app's singletons and cannot be built in a test.
final class HintPathGuardTests: XCTestCase {
    private var repoRoot: URL {
        // …/Tests/MetaWhispTests/Guards/HintPathGuardTests.swift → repo root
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

    /// Both director passes are built from the pack the model was shown. The
    /// vision pass used to be built from history alone, which killed every
    /// claim resting on the user's own records the moment eyes were needed.
    func testBothDirectorPassesReadTheSamePack() throws {
        let code = try serviceCode()
        let calls = lines(containing: "ScreenAgentCandidateAdapter.evidence(", in: code)
        XCTAssertEqual(calls.count, 2, "the text pass and the vision pass")
        guard calls.count == 2 else { return }
        // The vision call spans two lines; the argument may sit on the next one.
        let withPack = calls.filter { line in
            code[line...(min(line + 2, code.count - 1))].contains { $0.contains("pack: pack") }
        }
        XCTAssertEqual(withPack.count, 2, "each pass passes `pack: pack`")
    }

    /// Both director passes ground against the screen as the model was shown
    /// it (title plus the clipped text), never the full text it did not read.
    func testBothDirectorPassesGroundOnTheShownScreen() throws {
        let code = try serviceCode()
        let calls = lines(containing: "ScreenAgentCandidateAdapter.evidence(", in: code)
        let onShown = calls.filter { line in
            code[line...(min(line + 2, code.count - 1))].contains { $0.contains("ocrText: shownScreen") }
        }
        XCTAssertEqual(onShown.count, 2)
        XCTAssertEqual(lines(containing: "InsightPrompts.shownScreen(", in: code).count, 1,
                       "one shown screen for both passes")
    }

    /// The emptiness check ends the run when the lookup is EMPTY. Counting and
    /// ordering lines alone stayed green with the condition turned around.
    func testAnEmptyLookupIsWhatEndsTheRun() throws {
        let code = try serviceCode()
        guard let check = lines(containing: "pack.isEmpty", in: code).first else {
            return XCTFail("no emptiness check")
        }
        XCTAssertEqual(code[check].trimmingCharacters(in: .whitespaces), "guard !pack.isEmpty else {")
        let body = code[check...(min(check + 4, code.count - 1))].joined(separator: "\n")
        XCTAssertTrue(body.contains(#"runOutcome = "noLocalContext""#))
        XCTAssertTrue(body.contains("return"))
    }

    /// One lookup, one emptiness check, and both come before the budget is
    /// spent: an empty lookup ends the run without paying for it.
    func testTheLookupDecidesBeforeTheBudgetIsSpent() throws {
        let code = try serviceCode()
        let lookups = lines(containing: "HintLocalLookup.lookup(", in: code)
        let empties = lines(containing: "pack.isEmpty", in: code)
        let reserves = lines(containing: "ticket.reserve()", in: code)
        XCTAssertEqual(lookups.count, 1, "exactly one lookup site")
        XCTAssertEqual(empties.count, 1, "exactly one emptiness check")
        XCTAssertEqual(reserves.count, 1, "exactly one reservation site")
        guard let lookup = lookups.first, let empty = empties.first,
              let reserve = reserves.first else { return }
        XCTAssertLessThan(lookup, empty, "the lookup fills the pack the check reads")
        XCTAssertLessThan(empty, reserve, "an empty lookup ends the run before it spends")
    }

    /// What the run no longer does.
    func testTheGateTheLoopAndTheSummaryAreGone() throws {
        let code = try serviceCode()
        for gone in ["InsightInvestigator", "ActivitySummaryBuilder", "toolExecutor", "history:"] {
            XCTAssertEqual(lines(containing: gone, in: code), [], gone)
        }
    }
}
