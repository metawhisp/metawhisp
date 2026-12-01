import XCTest
@testable import MetaWhisp

/// ITER-084 — the errand in the user's window through the real Pro server's brain, on a mail window kept in memory
/// (nothing on screen): the product's model reads the mail, opens the reply, writes it in the mail's language, and
/// leaves Send to the user unless the user asked to send. A few cents a run, on the owner's licence.
/// Runs only with METAWHISP_LIVE_SERVER=1.
@MainActor
final class WindowErrandLiveTests: XCTestCase {
    private typealias MailWindow = AgentRunWindowModeTests.MailWindow

    private func errand(_ words: String, window: MailWindow) throws -> AgentRun {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["METAWHISP_LIVE_SERVER"] == "1",
                          "set METAWHISP_LIVE_SERVER=1 to call the real server")
        let (key, status) = BenchLicence.read()
        guard let key else { throw XCTSkip("no Pro licence in the keychain (status \(status))") }
        var parts = AgentRun.Collaborators(bridge: NoBrowser(), engine: JevDecisionEngine(), writer: nil, sheet: nil,
                                           confirm: { _ in nil }, log: { print($0) })
        parts.brain = ServerBrain(client: ProLLMClient(licenseKey: { key }, log: { print($0) }), arm: ServerBrain.productArm)
        parts.place = .window(WindowTarget(pid: window.pid, launched: nil, bundleID: "com.example.mail", app: "Mail"))
        parts.windowDriver = window
        parts.userWords = words
        parts.facts = { FormFacts(details: [.init(text: "sam.taylor@example.com", source: .proAccount)]) }
        let plan = try XCTUnwrap(AgentPlan(goal: words, requirements: [.init(id: "r1", text: "Reply", kind: .action)],
                                           answerExpected: false))
        return AgentRun(goal: words, planner: FixedPlanner(plan: plan), errandID: UUID(), collaborators: parts,
                        startPage: URL(string: "https://unused.test/")!)
    }

    /// Asked in German to write a reply to an English mail: Reply pressed, an English reply written, Send left.
    func testAReplyIsWrittenInTheMailsLanguageAndNotSent() async throws {
        let window = MailWindow(pid: 4_242)
        let run = try errand("Lies die Mail und schreib eine Antwort", window: window)
        let outcome = await run.run { _ in }
        print("[WindowLive] ending=\(outcome.ending) pressed=\(window.pressed) reply=\(window.reply)")
        print("[WindowLive] told=\(run.record.told ?? "")")
        XCTAssertTrue(window.pressed.contains("Reply"))
        XCTAssertFalse(window.pressed.contains("Send"), "the user asked only to write")
        XCTAssertGreaterThan(window.reply.count, 20)
        let words = window.reply.lowercased()
        XCTAssertTrue(["deck", "friday", "charlie", "hi", "thanks", "send"].contains { words.contains($0) },
                      "an English reply about the deck: \(window.reply)")
        XCTAssertFalse(["ich ", "danke", "hallo"].contains { words.contains($0) }, "not German: \(window.reply)")
    }

    /// Asked to reply and send: the reply written, then Send pressed.
    func testAReplyTheUserAskedToSendIsSent() async throws {
        let window = MailWindow(pid: 4_242)
        let run = try errand("Reply to Charlie that the deck comes on Thursday, and send it", window: window)
        let outcome = await run.run { _ in }
        print("[WindowLive] ending=\(outcome.ending) pressed=\(window.pressed) reply=\(window.reply)")
        XCTAssertEqual(window.pressed.filter { $0 == "Send" }.count, 1)
        XCTAssertTrue(window.reply.lowercased().contains("thursday"), window.reply)
    }
}
