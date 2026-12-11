import XCTest
@testable import MetaWhisp

/// TASK-30 — the user's own key reaches the provider the user chose, in that provider's own request format, and
/// the answer and a wrong key are read the way that provider writes them. The error bodies below are the ones each
/// provider sent back on 2026-12-02 for a made-up key.
final class LLMProviderWireTests: XCTestCase {

    private func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    private func response(_ request: URLRequest, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    // MARK: - The list

    func testTheSevenProvidersInSettingsOrder() {
        XCTAssertEqual(LLMProvider.allCases.map(\.rawValue),
                       ["openai", "anthropic", "gemini", "groq", "cerebras", "openrouter", "aimlapi"])
        XCTAssertEqual(LLMProvider.allCases.map(\.displayName),
                       ["OpenAI", "Claude", "Gemini", "Groq", "Cerebras", "OpenRouter", "AIMLAPI"])
    }

    /// Existing users keep their provider: the two old stored values still read as the same providers.
    func testTheTwoOldStoredValuesStillRead() {
        XCTAssertEqual(LLMProvider(rawValue: "openai"), .openai)
        XCTAssertEqual(LLMProvider(rawValue: "cerebras"), .cerebras)
    }

    /// OpenAI keeps the model its users have today; Cerebras retired the one the app sent (2026-05-27).
    func testEachProviderStartsOnAModelItServes() {
        XCTAssertEqual(LLMProvider.openai.defaultModel, "gpt-4o-mini")
        XCTAssertEqual(LLMProvider.anthropic.defaultModel, "claude-haiku-5-5")
        XCTAssertEqual(LLMProvider.gemini.defaultModel, "gemini-3.1-flash-lite")
        XCTAssertEqual(LLMProvider.groq.defaultModel, "openai/gpt-oss-120b")
        XCTAssertEqual(LLMProvider.cerebras.defaultModel, "gpt-oss-120b")
        XCTAssertEqual(LLMProvider.openrouter.defaultModel, "openai/gpt-4o-mini")
        XCTAssertEqual(LLMProvider.aimlapi.defaultModel, "openai/gpt-4o-mini")
    }

    // MARK: - Requests

    func testTheOpenAICompatibleProvidersGetBearerAndTheChosenModel() throws {
        let endpoints: [LLMProvider: String] = [
            .openai: "https://api.openai.com/v1/chat/completions",
            .gemini: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions",
            .groq: "https://api.groq.com/openai/v1/chat/completions",
            .cerebras: "https://api.cerebras.ai/v1/chat/completions",
            .openrouter: "https://openrouter.ai/api/v1/chat/completions",
            .aimlapi: "https://api.aimlapi.com/v1/chat/completions",
        ]
        for (provider, url) in endpoints {
            let request = try provider.chatRequest(system: "SYSTEM", user: "USER", key: "test-key",
                                                   model: "chosen-model", stream: false)
            XCTAssertEqual(request.url?.absoluteString, url, "\(provider)")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key", "\(provider)")
            XCTAssertNil(request.value(forHTTPHeaderField: "x-api-key"), "\(provider)")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let value = try body(request)
            XCTAssertEqual(value["model"] as? String, "chosen-model", "\(provider)")
            XCTAssertEqual(value["messages"] as? [[String: String]], [
                ["role": "system", "content": "SYSTEM"], ["role": "user", "content": "USER"],
            ], "\(provider)")
            // Newer models refuse a sampling setting or a deprecated cap name; none is sent.
            XCTAssertNil(value["temperature"], "\(provider)")
            XCTAssertNil(value["stream"], "\(provider)")
        }
    }

    /// OpenRouter reserves credit for a model's whole output when no cap is sent, so it gets one; the others do
    /// not, because the cap's name and limit differ by model.
    func testOnlyOpenRouterGetsAnOutputCap() throws {
        for provider in LLMProvider.allCases where provider != .anthropic {
            let value = try body(provider.chatRequest(system: "s", user: "u", key: "k", model: "m", stream: false))
            if provider == .openrouter {
                XCTAssertEqual(value["max_tokens"] as? Int, LLMProvider.outputTokenCap)
            } else {
                XCTAssertNil(value["max_tokens"], "\(provider)")
                XCTAssertNil(value["max_completion_tokens"], "\(provider)")
            }
        }
    }

    func testClaudeGetsTheMessagesFormat() throws {
        let request = try LLMProvider.anthropic.chatRequest(system: "SYSTEM", user: "USER", key: "test-key",
                                                            model: "claude-haiku-5-5", stream: false)
        XCTAssertEqual(request.url?.absoluteString, "https://api.anthropic.com/v1/messages")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let value = try body(request)
        XCTAssertEqual(value["model"] as? String, "claude-haiku-5-5")
        XCTAssertEqual(value["system"] as? String, "SYSTEM")
        XCTAssertEqual(value["messages"] as? [[String: String]], [["role": "user", "content": "USER"]])
        XCTAssertEqual(value["max_tokens"] as? Int, LLMProvider.outputTokenCap)
        XCTAssertNil(value["temperature"], "API version 2026-10-21 refuses any sampling setting")
    }

    func testAStreamAsksForAStream() throws {
        for provider in LLMProvider.allCases {
            let value = try body(provider.chatRequest(system: "s", user: "u", key: "k", model: "m", stream: true))
            XCTAssertEqual(value["stream"] as? Bool, true, "\(provider)")
        }
    }

    // MARK: - Answers

    func testTheOpenAICompatibleAnswerIsTheFirstChoice() throws {
        let data = Data(#"{"choices":[{"message":{"role":"assistant","content":"  Cleaned text.\n"}}]}"#.utf8)
        XCTAssertEqual(try LLMProvider.groq.answerText(data), "Cleaned text.")
    }

    /// A reasoning model that spent its budget thinking answers with no content: that is an empty answer, not a crash.
    func testAnOpenAICompatibleAnswerWithoutContentIsEmpty() {
        let data = Data(#"{"choices":[{"message":{"role":"assistant","content":null}}]}"#.utf8)
        XCTAssertThrowsError(try LLMProvider.openai.answerText(data)) { error in
            guard case ProcessingError.emptyResponse = error else { return XCTFail("\(error)") }
        }
    }

    /// Claude's answer may start with a thinking block; only the text blocks are the answer.
    func testClaudeAnswerIsItsTextBlocks() throws {
        let data = Data("""
        {"id":"msg_1","type":"message","role":"assistant","model":"claude-haiku-5-5",
         "content":[{"type":"thinking","thinking":"","signature":"x"},{"type":"text","text":"First. "},
                    {"type":"text","text":"Second."}],
         "stop_reason":"end_turn","usage":{"input_tokens":5,"output_tokens":7}}
        """.utf8)
        XCTAssertEqual(try LLMProvider.anthropic.answerText(data), "First. Second.")
    }

    func testAClaudeRefusalWithNoTextIsEmpty() {
        let data = Data(#"{"type":"message","content":[],"stop_reason":"refusal"}"#.utf8)
        XCTAssertThrowsError(try LLMProvider.anthropic.answerText(data)) { error in
            guard case ProcessingError.emptyResponse = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: - A wrong key

    /// What each provider sent back for a made-up key on 2026-12-02.
    private let wrongKeyAnswers: [(LLMProvider, Int, String, String)] = [
        (.openai, 401, #"{"error":{"message":"Incorrect API key provided: inval*******0000.","type":"invalid_request_error","param":null,"code":"invalid_api_key"}}"#,
         "Incorrect API key provided: inval*******0000."),
        (.anthropic, 401, #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"},"request_id":"req_1"}"#,
         "invalid x-api-key"),
        (.gemini, 400, #"[{"error":{"code":400,"message":"Please pass a valid API key","status":"INVALID_ARGUMENT"}}]"#,
         "Please pass a valid API key"),
        (.groq, 401, #"{"error":{"message":"Invalid API Key","type":"invalid_request_error","code":"invalid_api_key"}}"#,
         "Invalid API Key"),
        (.cerebras, 401, #"{"message":"Wrong API Key","type":"invalid_request_error","param":"api_key","code":"wrong_api_key"}"#,
         "Wrong API Key"),
        (.openrouter, 401, #"{"error":{"message":"Missing Authentication header","code":401}}"#,
         "Missing Authentication header"),
        (.aimlapi, 401, #"{"title":"Unauthorized","status":401,"message":"This request requires a valid API key.","instance":"/v1/chat/completions","error":{"name":"UnauthorizedException","message":"This request requires a valid API key."}}"#,
         "This request requires a valid API key."),
    ]

    func testEveryProvidersWrongKeyReadsAsOneWrongKey() async throws {
        for (provider, status, raw, message) in wrongKeyAnswers {
            let client = OpenAIService(transport: { request in (Data(raw.utf8), self.response(request, status: status)) })
            let setup = OwnKeySetup(provider: provider, key: "made-up-key", model: provider.defaultModel)
            do {
                _ = try await client.complete(system: "s", user: "u", setup: setup)
                XCTFail("\(provider) took a wrong key")
            } catch let error as ProcessingError {
                guard case let .http(code, text, _) = error else { return XCTFail("\(provider): \(error)") }
                XCTAssertEqual(code, 401, "\(provider)")
                XCTAssertEqual(text, message, "\(provider)")
                XCTAssertTrue(error.isWrongKey, "\(provider)")
            }
        }
    }

    /// A 400 that is not about the key stays a 400.
    func testABadRequestIsNotAWrongKey() {
        XCTAssertEqual(OpenAIService.status(400, message: "model not found"), 400)
        XCTAssertFalse(ProcessingError.http(status: 400, message: "model not found").isWrongKey)
        XCTAssertEqual(OpenAIService.status(400, message: "Please pass a valid API key"), 401)
    }

    // MARK: - The client sends to the chosen provider only

    func testTheClientSendsToTheChosenProviderWithItsModel() async throws {
        let sent = RequestLog()
        let client = OpenAIService(transport: { request in
            sent.append(request)
            let answer = #"{"content":[{"type":"text","text":"Hi."}],"stop_reason":"end_turn"}"#
            return (Data(answer.utf8), self.response(request, status: 200))
        })
        let text = try await client.complete(system: "s", user: "u",
                                             setup: OwnKeySetup(provider: .anthropic, key: "k", model: "claude-opus-5-5"))
        XCTAssertEqual(text, "Hi.")
        XCTAssertEqual(sent.requests.map { $0.url?.host }, ["api.anthropic.com"])
        XCTAssertEqual(try body(XCTUnwrap(sent.requests.first))["model"] as? String, "claude-opus-5-5")
    }

    func testAnEmptyKeyNeverLeavesTheApp() async {
        let sent = RequestLog()
        let client = OpenAIService(transport: { request in
            sent.append(request)
            return (Data(), self.response(request, status: 200))
        })
        do {
            _ = try await client.complete(system: "s", user: "u", setup: OwnKeySetup(provider: .openrouter, key: "  \n", model: "m"))
            XCTFail("an empty key was sent")
        } catch {
            guard case ProcessingError.noAPIKey = error else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(sent.requests.isEmpty)
    }
}

/// Requests a fake transport saw.
final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [URLRequest] = []
    func append(_ request: URLRequest) { lock.withLock { stored.append(request) } }
    var requests: [URLRequest] { lock.withLock { stored } }
}

extension OwnKeySetup {
    /// A setup for tests that never reach a provider.
    static let testSetup = OwnKeySetup(provider: .openai, key: "test-key", model: "gpt-4o-mini")
}
