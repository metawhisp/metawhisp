import XCTest
@testable import MetaWhisp

/// ITER-084 — the service and an errand in the user's window: no browser is asked, no Allow of one waited for; the
/// run gets the window and the user's own words; it waits for no other errand.
@MainActor
final class AgentServiceWindowTests: XCTestCase {
    private let target = WindowTarget(pid: 4_242, launched: nil, bundleID: "com.example.mail", app: "Mail")

    func testAWindowErrandAsksNoBrowserAndGetsTheWindowAndTheUsersWords() async {
        let h = AgentServiceHarness()
        h.allowed = false
        let service = h.makeService()
        let admission = service.start(goal: "Reply to Charlie", origin: .chat(messageID: UUID()), place: .window(target),
                                      userWords: "write him a reply")
        guard case .started = admission else { return XCTFail("\(admission)") }
        await h.until({ !h.runners.isEmpty }, "the run")
        XCTAssertEqual(h.link.asked, 0, "no browser asked")
        XCTAssertNil(service.disclosure, "no Allow of a browser waited for")
        XCTAssertEqual(h.runners.first?.setup.place, .window(target))
        XCTAssertEqual(h.runners.first?.setup.userWords, "write him a reply")
        XCTAssertTrue(h.runners.first?.setup.bridge is NoBrowser)
        h.runners.first?.finish(ErrandOutcome(ending: .done, answer: "ok", sources: [], sheet: nil, rows: 0))
    }

    func testTheComputerErrandNeedsNoBrowserEvenWithoutACapturedWindow() async {
        let h = AgentServiceHarness()
        h.allowed = false
        let service = h.makeService()
        let first = service.start(goal: "Pause", origin: .chat(messageID: UUID()), place: .computer(nil))
        guard case .started = first else { return XCTFail("\(first)") }
        await h.until({ !h.runners.isEmpty }, "the run")
        XCTAssertEqual(service.start(goal: "Play", origin: .chat(messageID: UUID()), place: .computer(target)),
                       .refused(.busy))
        XCTAssertEqual(h.link.asked, 0)
        XCTAssertNil(service.disclosure)
        XCTAssertEqual(h.runners.first?.setup.place, .computer(nil))
        XCTAssertTrue(h.runners.first?.setup.bridge is NoBrowser)
        h.runners.first?.finish(ErrandOutcome(ending: .done, answer: "ok", sources: [], sheet: nil, rows: 0))
    }

    /// While another errand runs, one in the user's window is refused, not queued: by its turn the window may be
    /// another. A browser errand still queues.
    func testAWindowErrandWaitsForNone() async {
        let h = AgentServiceHarness()
        let service = h.makeService()
        _ = service.start(goal: "Collect ten shops", origin: .chat(messageID: UUID()))
        let window = service.start(goal: "Reply", origin: .chat(messageID: UUID()), place: .window(target))
        XCTAssertEqual(window, .refused(.busy))
        guard case .queued = service.start(goal: "Collect ten more", origin: .chat(messageID: UUID())) else {
            return XCTFail("a browser errand still queues")
        }
    }
}
