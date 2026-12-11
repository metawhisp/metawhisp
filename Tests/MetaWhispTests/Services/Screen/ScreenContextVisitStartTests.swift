import XCTest
@testable import MetaWhisp

/// Where "earlier screens" begin for a hint run: the start of the visit the
/// row belongs to, and only while that visit is still the one on screen. A row
/// of a visit the user has left has no start to count from; answering with one
/// would let a hint about a window nobody is in look up "earlier" screens.
@MainActor
final class ScreenContextVisitStartTests: XCTestCase {

    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func visit(_ id: UUID) -> ContextVisit {
        ContextVisit(id: id, generation: 2, bundleID: "com.example.app", appName: "App",
                     normalizedTitle: "doc", rawTitle: "doc", windowID: nil, displayID: nil,
                     startedAt: start)
    }

    func testARowOfTheVisitOnScreenAnswersWithThatVisitsStart() {
        let id = UUID()
        XCTAssertEqual(ScreenContextService.visitStart(ofRowIn: id, current: visit(id)), start)
    }

    func testARowOfAVisitTheUserLeftHasNoStart() {
        XCTAssertNil(ScreenContextService.visitStart(ofRowIn: UUID(), current: visit(UUID())))
    }

    func testNoVisitOnScreenMeansNoStart() {
        XCTAssertNil(ScreenContextService.visitStart(ofRowIn: UUID(), current: nil))
    }

    /// The row fell out of the bounded row-to-visit map, or was never saved.
    func testARowWithNoKnownVisitHasNoStart() {
        XCTAssertNil(ScreenContextService.visitStart(ofRowIn: nil, current: visit(UUID())))
    }
}
