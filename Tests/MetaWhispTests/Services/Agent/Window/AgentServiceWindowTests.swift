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

    /// TASK-3.12 — every event of an errand in an app's window says which app, its end too: its card names it.
    /// A browser errand's events name none.
    func testAWindowErrandsEventsNameItsApp() async {
        let h = AgentServiceHarness()
        defer { h.cleanUp() }
        let service = h.makeService()
        for place in [ErrandPlace.computer(target), .window(target)] {
            let id = service.start(goal: "Reply to Charlie", origin: .chat(messageID: UUID()), place: place).id!
            let run = await h.runner(for: id)
            run?.say(.working(title: "Reply to Charlie", done: 0, wanted: nil))
            service.stop(id)
            let updates = h.updates.filter { $0.id == id }
            XCTAssertEqual(updates.count, 2, "its work and its end")
            XCTAssertEqual(updates.map(\.app), ["Mail", "Mail"])
        }
        // Stopped before its run said anything: the end alone names the app.
        let early = service.start(goal: "Reply to Charlie", origin: .chat(messageID: UUID()), place: .computer(target)).id!
        service.stop(early)
        XCTAssertEqual(h.updates.filter { $0.id == early }.map(\.app), ["Mail"])
        XCTAssertNil(ErrandPlace.computer(nil).app, "no app could be told")

        h.link.connect()
        let web = service.start(goal: "Collect ten shops", origin: .chat(messageID: UUID())).id!
        let run = await h.runner(for: web)
        run?.say(.working(title: "Shops", done: 0, wanted: 10))
        service.stop(web)
        let updates = h.updates.filter { $0.id == web }
        XCTAssertFalse(updates.isEmpty)
        XCTAssertEqual(updates.compactMap(\.app), [], "a browser errand names no app")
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
