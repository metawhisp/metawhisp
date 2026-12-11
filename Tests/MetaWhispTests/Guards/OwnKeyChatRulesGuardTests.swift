import XCTest
@testable import MetaWhisp

/// MetaChat on the user's own provider reads tool calls from the model's text, so it sends the text transport's rules,
/// the ones that say an errand call is the whole reply (2026-12-03, live: under the plain rules the model wrote a
/// sentence before the call and nothing started). The send path's provider client is not injectable, so this reads the
/// source of that branch.
final class OwnKeyChatRulesGuardTests: XCTestCase {
    private var chatService: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Services/Intelligence/ChatService.swift")
    }

    func testMetaChatOnTheUsersOwnProviderSendsTheTextTransportsRules() throws {
        let source = try String(contentsOf: chatService, encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "case .ownKey(let setup):"), "the own-key branch of send")
        let end = try XCTUnwrap(source.range(of: "case .none:", range: start.upperBound..<source.endIndex))
        let branch = source[start.upperBound..<end.lowerBound]
        XCTAssertTrue(branch.contains("runTextAgenticLoop("))
        XCTAssertTrue(branch.contains("rules: Self.textSystemPrompt(canRunErrands:)"))
        XCTAssertFalse(branch.contains("Self.systemPrompt(canRunErrands:)"))
    }
}
