import XCTest
@testable import MetaWhisp

/// TASK-38 — the brain on the user's own key: each call goes to the provider the user chose, in that provider's own
/// format, with the step's tool call forced; the answer is taken only when it is that call. Requests and answers are
/// the providers' documented shapes; no key is real and nothing reaches a network.
@MainActor
final class OwnKeyBrainTests: XCTestCase {
    private static let messages: [CDPValue] = [["role": "system", "content": "Rules of the step."],
                                               ["role": "user", "content": "<window_state>Notes</window_state>"]]
    private static let tool: CDPValue = [
        "type": "function",
        "function": ["name": "AgentOutput", "description": "The step.",
                     "parameters": ["type": "object", "properties": ["memory": ["type": "string"]]]],
    ]
    private static let call = #"{"memory":"m","action":[{"done":{"text":"ok","success":true}}]}"#

    private func setup(_ provider: LLMProvider) -> OwnKeySetup {
        OwnKeySetup(provider: provider, key: "test-key", model: provider.defaultModel)
    }

    private func body(_ request: URLRequest?) throws -> CDPValue {
        try CDPValue.decode(String(decoding: try XCTUnwrap(request?.httpBody), as: UTF8.self))
    }

    // MARK: - The request

    func testAStepOnAnOpenAICompatibleProviderForcesTheToolCall() throws {
        for provider in LLMProvider.allCases where provider.wireFormat == .openAICompatible && provider != .openai {
            let request = OwnKeyBrain.request(setup(provider), messages: Self.messages, tools: [Self.tool])
            XCTAssertEqual(request?.url, provider.chatEndpoint, provider.rawValue)
            XCTAssertEqual(request?.httpMethod, "POST")
            XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), "Bearer test-key", provider.rawValue)
            XCTAssertEqual(request?.value(forHTTPHeaderField: "Content-Type"), "application/json")
            let sent = try body(request)
            XCTAssertEqual(sent["model"]?.string, provider.defaultModel)
            XCTAssertEqual(sent["messages"], .array(Self.messages), "the step's messages as they are")
            XCTAssertEqual(sent["tools"], .array([Self.tool]))
            XCTAssertEqual(sent["tool_choice"], ["type": "function", "function": ["name": "AgentOutput"]], provider.rawValue)
            XCTAssertEqual(sent["max_tokens"]?.int, provider == .openrouter ? LLMProvider.outputTokenCap : nil, provider.rawValue)
        }
    }

    func testACallWithoutToolsForcesNone() throws {
        for provider in LLMProvider.allCases {
            let request = OwnKeyBrain.request(setup(provider), messages: Self.messages, tools: [])
            XCTAssertEqual(request?.url, provider.chatEndpoint, "text is asked where the provider's chat is: \(provider.rawValue)")
            let sent = try body(request)
            XCTAssertNil(sent["tools"], provider.rawValue)
            XCTAssertNil(sent["tool_choice"], provider.rawValue)
        }
    }

    /// OpenAI's own models call tools through its Responses API — its newer ones only there (OpenAI's function
    /// calling guide, read 2026-12-03): the step goes to it in its own shape, the tool flat, the call forced.
    func testAStepOnOpenAIGoesToItsResponsesAPI() throws {
        let request = OwnKeyBrain.request(setup(.openai), messages: Self.messages, tools: [Self.tool])
        XCTAssertEqual(request?.url?.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        let sent = try body(request)
        XCTAssertEqual(sent["model"]?.string, LLMProvider.openai.defaultModel)
        XCTAssertEqual(sent["instructions"]?.string, "Rules of the step.")
        XCTAssertEqual(sent["input"], [["role": "user", "content": "<window_state>Notes</window_state>"]])
        // Not strict: Responses would otherwise make every property of the schema required (OpenAI's guide, strict
        // mode), and a step's actions are optional siblings of which exactly one is given.
        XCTAssertEqual(sent["tools"], [["type": "function", "name": "AgentOutput", "description": "The step.",
                                        "parameters": ["type": "object", "properties": ["memory": ["type": "string"]]],
                                        "strict": false]])
        XCTAssertEqual(sent["tool_choice"], ["type": "function", "name": "AgentOutput"])
        XCTAssertNil(sent["messages"])
    }

    /// A model that does not take a forced call — Claude's newer ones answer 400 to it (Anthropic's tool use guide) —
    /// is asked with the choice left to it and the tool named in the rules: one call at most, never a forced one.
    func testAnUnforcedStepNamesTheToolAndLeavesTheChoice() throws {
        let nudge = "Answer by calling the AgentOutput tool, once. Do not answer in text."
        let claude = try body(OwnKeyBrain.request(setup(.anthropic), messages: Self.messages, tools: [Self.tool], forced: false))
        XCTAssertEqual(claude["tool_choice"], ["type": "auto", "disable_parallel_tool_use": true])
        XCTAssertEqual(claude["system"]?.string, "Rules of the step.\n\n" + nudge)
        XCTAssertNotNil(claude["tools"])
        let groq = try body(OwnKeyBrain.request(setup(.groq), messages: Self.messages, tools: [Self.tool], forced: false))
        XCTAssertEqual(groq["tool_choice"]?.string, "auto")
        XCTAssertEqual(groq["messages"]?.array?.first, ["role": "system", "content": .string("Rules of the step.\n\n" + nudge)])
        XCTAssertEqual(groq["messages"]?.array?.last, Self.messages.last)
        let openAI = try body(OwnKeyBrain.request(setup(.openai), messages: Self.messages, tools: [Self.tool], forced: false))
        XCTAssertEqual(openAI["tool_choice"]?.string, "auto")
        XCTAssertEqual(openAI["instructions"]?.string, "Rules of the step.\n\n" + nudge)
        // A call without tools has nothing to name.
        let text = try body(OwnKeyBrain.request(setup(.anthropic), messages: Self.messages, tools: [], forced: false))
        XCTAssertEqual(text["system"]?.string, "Rules of the step.")
    }

    func testAStepOnClaudeIsItsOwnMessagesFormat() throws {
        let request = OwnKeyBrain.request(setup(.anthropic), messages: Self.messages, tools: [Self.tool])
        XCTAssertEqual(request?.url, LLMProvider.anthropic.chatEndpoint)
        XCTAssertEqual(request?.value(forHTTPHeaderField: "x-api-key"), "test-key")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "anthropic-version"), LLMProvider.anthropicVersion)
        XCTAssertNil(request?.value(forHTTPHeaderField: "Authorization"))
        let sent = try body(request)
        XCTAssertEqual(sent["model"]?.string, LLMProvider.anthropic.defaultModel)
        XCTAssertEqual(sent["system"]?.string, "Rules of the step.", "the system message is the request's own field")
        XCTAssertEqual(sent["messages"], [["role": "user", "content": "<window_state>Notes</window_state>"]])
        XCTAssertEqual(sent["max_tokens"]?.int, LLMProvider.outputTokenCap, "Claude requires one")
        XCTAssertEqual(sent["tools"], [["name": "AgentOutput", "description": "The step.",
                                        "input_schema": ["type": "object", "properties": ["memory": ["type": "string"]]]]])
        XCTAssertEqual(sent["tool_choice"], ["type": "tool", "name": "AgentOutput"])
    }

    // MARK: - The answer

    private func openAI(_ message: String, finish: String = "tool_calls") -> Data {
        Data(#"{"id":"chatcmpl-1","choices":[{"index":0,"message":\#(message),"finish_reason":"\#(finish)"}],"usage":{"prompt_tokens":120,"completion_tokens":30,"total_tokens":150}}"#.utf8)
    }

    private func claude(_ content: String, stop: String = "tool_use") -> Data {
        Data(#"{"id":"msg_1","type":"message","role":"assistant","content":\#(content),"stop_reason":"\#(stop)","usage":{"input_tokens":120,"output_tokens":30}}"#.utf8)
    }

    private func read(_ data: Data, _ provider: LLMProvider, status: Int = 200, tools: Bool = true) -> ProLLMClient.Outcome {
        OwnKeyBrain.outcome(data, status: status, provider: provider, offered: tools ? ["AgentOutput"] : [])
    }

    private func answer(_ outcome: ProLLMClient.Outcome, file: StaticString = #filePath, line: UInt = #line) throws -> ProLLMClient.Answer {
        guard case .answered(let answer) = outcome else {
            XCTFail("not answered: \(outcome)", file: file, line: line)
            throw CancellationError()
        }
        return answer
    }

    func testAnOpenAICompatibleToolCallIsTheStep() throws {
        let arguments = try CDPValue.string(Self.call).encoded()
        let message = #"{"role":"assistant","content":null,"tool_calls":[{"id":"call_1","type":"function","function":{"name":"AgentOutput","arguments":\#(arguments)}}]}"#
        let step = try answer(read(openAI(message), .groq))
        XCTAssertEqual(step.toolCalls, [.init(id: "call_1", name: "AgentOutput", arguments: Self.call)])
        XCTAssertEqual(step.finishReason, "tool_calls")
        XCTAssertEqual([step.inputTokens, step.outputTokens], [120, 30])
        XCTAssertEqual(step.costUSD, 0, "the user's own money: the errand's dollars are not spent")
        XCTAssertNotNil(BrainTurn(arguments: step.toolCalls[0].arguments, clearByDefault: true), "the loop reads it as a turn")
    }

    private func responses(_ output: String, status: String = "completed") -> Data {
        Data(#"{"id":"resp_1","status":"\#(status)","output":\#(output),"usage":{"input_tokens":120,"output_tokens":30}}"#.utf8)
    }

    /// OpenAI's Responses answer: the call is an output item of its own, beside the model's reasoning.
    func testOpenAIsFunctionCallIsTheStep() throws {
        let arguments = try CDPValue.string(Self.call).encoded()
        let output = #"[{"id":"rs_1","type":"reasoning","summary":[]},{"id":"fc_1","call_id":"call_1","type":"function_call","name":"AgentOutput","arguments":\#(arguments)}]"#
        let step = try answer(read(responses(output), .openai))
        XCTAssertEqual(step.toolCalls, [.init(id: "call_1", name: "AgentOutput", arguments: Self.call)])
        XCTAssertEqual([step.inputTokens, step.outputTokens], [120, 30])
        XCTAssertEqual(step.costUSD, 0)
        let words = #"[{"id":"msg_1","type":"message","role":"assistant","content":[{"type":"output_text","text":"I would click Reply."}]}]"#
        XCTAssertEqual(read(responses(words), .openai), .invalid, "words are no step")
        let other = #"[{"id":"fc_1","call_id":"c","type":"function_call","name":"Search","arguments":"{}"}]"#
        XCTAssertEqual(read(responses(other), .openai), .invalid)
        let cut = #"[{"id":"fc_1","call_id":"c","type":"function_call","name":"AgentOutput","arguments":"{}"}]"#
        XCTAssertEqual(read(responses(cut, status: "incomplete"), .openai), .invalid, "cut short")
        XCTAssertEqual(read(responses("[]"), .openai), .invalid)
    }

    func testClaudesToolUseIsTheStep() throws {
        let content = #"[{"type":"text","text":"Finishing."},{"type":"tool_use","id":"toolu_1","name":"AgentOutput","input":\#(Self.call)}]"#
        let step = try answer(read(claude(content), .anthropic))
        XCTAssertEqual(step.toolCalls.count, 1)
        XCTAssertEqual(step.toolCalls[0].id, "toolu_1")
        XCTAssertEqual(step.toolCalls[0].name, "AgentOutput")
        XCTAssertEqual(try CDPValue.decode(step.toolCalls[0].arguments), try CDPValue.decode(Self.call), "the input, as JSON text")
        XCTAssertEqual(step.text, "Finishing.")
        XCTAssertEqual([step.inputTokens, step.outputTokens], [120, 30])
        XCTAssertEqual(step.costUSD, 0)
    }

    /// With the tool offered, only its call is an answer: words, another tool's call, arguments that are no object
    /// and an answer cut short are none — the loop counts a failed turn and ends after three, never acting on them.
    func testAStepThatIsNotTheToolsCallIsNoAnswer() throws {
        let words = #"{"role":"assistant","content":"I would click Reply."}"#
        let other = #"{"role":"assistant","content":null,"tool_calls":[{"id":"c","type":"function","function":{"name":"Search","arguments":"{}"}}]}"#
        let list = #"{"role":"assistant","content":null,"tool_calls":[{"id":"c","type":"function","function":{"name":"AgentOutput","arguments":"[1]"}}]}"#
        let broken = #"{"role":"assistant","content":null,"tool_calls":[{"id":"c","type":"function","function":{"name":"AgentOutput","arguments":"{\"memory\":"}}]}"#
        let whole = #"{"role":"assistant","content":null,"tool_calls":[{"id":"c","type":"function","function":{"name":"AgentOutput","arguments":"{}"}}]}"#
        for message in [words, other, list, broken] { XCTAssertEqual(read(openAI(message), .groq), .invalid, message) }
        XCTAssertEqual(read(openAI(whole, finish: "length"), .groq), .invalid, "cut by length")
        XCTAssertEqual(read(claude(#"[{"type":"text","text":"I would click Reply."}]"#, stop: "end_turn"), .anthropic), .invalid)
        XCTAssertEqual(read(claude(#"[{"type":"tool_use","id":"t","name":"Search","input":{}}]"#), .anthropic), .invalid)
        XCTAssertEqual(read(claude(#"[{"type":"tool_use","id":"t","name":"AgentOutput","input":{}}]"#, stop: "max_tokens"), .anthropic), .invalid)
        XCTAssertEqual(read(Data("not json".utf8), .groq), .invalid)
        XCTAssertEqual(read(Data(#"{"choices":[]}"#.utf8), .groq), .invalid)
        XCTAssertEqual(read(Data("not json".utf8), .openai), .invalid)
    }

    /// A call without tools — the check, an extract, what the words allow — is answered in text; a reasoning model's
    /// own thinking is not the answer.
    func testACallWithoutToolsIsAnsweredInText() throws {
        let said = try answer(read(openAI(#"{"role":"assistant","content":"<think>{\"send\":true}</think>{\"send\": false}"}"#, finish: "stop"), .groq, tools: false))
        XCTAssertEqual(said.text, #"{"send": false}"#)
        XCTAssertEqual(said.toolCalls, [])
        let claudeSaid = try answer(read(claude(#"[{"type":"thinking","thinking":"{\"send\":true}"},{"type":"text","text":"{\"send\": false}"}]"#, stop: "end_turn"), .anthropic, tools: false))
        XCTAssertEqual(claudeSaid.text, #"{"send": false}"#)
        XCTAssertEqual(read(openAI(#"{"role":"assistant","content":"  "}"#, finish: "stop"), .openai, tools: false), .invalid)
        XCTAssertEqual(read(claude("[]", stop: "end_turn"), .anthropic, tools: false), .invalid)
    }

    // MARK: - The call

    /// One request a call, to the provider's own address with the user's key, and nothing to MetaWhisp's server.
    func testThinkAsksTheProviderOnceAndNobodyElse() async throws {
        for provider in [LLMProvider.openai, .anthropic, .gemini] {
            let sent = Sent()
            let content = #"[{"type":"tool_use","id":"t","name":"AgentOutput","input":\#(Self.call)}]"#
            let arguments = try CDPValue.string(Self.call).encoded()
            let message = #"{"role":"assistant","content":null,"tool_calls":[{"id":"c","type":"function","function":{"name":"AgentOutput","arguments":\#(arguments)}}]}"#
            let item = #"[{"id":"fc_1","call_id":"c","type":"function_call","name":"AgentOutput","arguments":\#(arguments)}]"#
            let data = provider == .anthropic ? claude(content) : provider == .openai ? responses(item) : openAI(message)
            let brain = OwnKeyBrain(setup: setup(provider)) { request in
                sent.add(request)
                return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            let step = try answer(try await brain.think(Self.messages, tools: [Self.tool]))
            XCTAssertEqual(step.toolCalls.first?.name, "AgentOutput", provider.rawValue)
            XCTAssertEqual(sent.requests.map(\.url?.host), [provider.chatEndpoint.host], provider.rawValue)
            XCTAssertFalse(sent.requests.contains { $0.url?.host?.hasSuffix("metawhisp.com") == true })
        }
    }

    /// A provider that answers 400 to the forced call is asked once more with the choice left to the model, and so for
    /// the rest of the errand: one refused request an errand, never one a step. A 400 that is not about the choice
    /// stays no answer.
    func testAForcedCallTheProviderRefusesIsAskedAgainUnforcedAndRemembered() async throws {
        let sent = Sent()
        let content = #"[{"type":"tool_use","id":"t","name":"AgentOutput","input":\#(Self.call)}]"#
        let good = claude(content)
        let brain = OwnKeyBrain(setup: setup(.anthropic)) { request in
            sent.add(request)
            let body = try CDPValue.decode(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
            let forced = body["tool_choice"]?["type"]?.string == "tool"
            return (forced ? Data(#"{"type":"error","error":{"type":"invalid_request_error","message":"tool_choice"}}"#.utf8) : good,
                    HTTPURLResponse(url: request.url!, statusCode: forced ? 400 : 200, httpVersion: nil, headerFields: nil)!)
        }
        func choices() throws -> [String] {
            try sent.requests.map { try body($0)["tool_choice"]?["type"]?.string ?? "none" }
        }
        _ = try answer(try await brain.think(Self.messages, tools: [Self.tool]))
        XCTAssertEqual(try choices(), ["tool", "auto"], "refused forced, asked again unforced")
        _ = try answer(try await brain.think(Self.messages, tools: [Self.tool]))
        XCTAssertEqual(try choices(), ["tool", "auto", "auto"], "remembered for the errand")
        _ = try await brain.think(Self.messages, tools: [])
        XCTAssertEqual(try choices().last, "none", "a call without tools is as before")
        // A 400 to the unforced call too is no answer, and nothing more is asked.
        let refusing = Sent()
        let bad = OwnKeyBrain(setup: setup(.anthropic)) { request in
            refusing.add(request)
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!)
        }
        let outcome = try await bad.think(Self.messages, tools: [Self.tool])
        XCTAssertEqual(outcome, .invalid)
        XCTAssertEqual(refusing.requests.count, 2)
    }

    /// What the provider refuses or cannot do now is said as it is; a failed connection is the provider not answering.
    func testAProvidersRefusalsAreReadAsTheyAre() async throws {
        XCTAssertEqual(read(Data(), .openai, status: 401), .refused(.noPro), "the key was not taken: the errand ends at once")
        XCTAssertEqual(read(Data(), .anthropic, status: 403), .refused(.noPro))
        XCTAssertEqual(read(Data(), .openai, status: 429), .unavailable(retryAfter: nil), "asked again once, later")
        XCTAssertEqual(read(Data(), .openai, status: 500), .unavailable(retryAfter: nil))
        XCTAssertEqual(read(Data(), .anthropic, status: 529), .unavailable(retryAfter: nil))
        XCTAssertEqual(read(Data(), .openai, status: 400), .invalid)
        XCTAssertEqual(read(Data(), .openai, status: 404), .invalid, "a model the provider does not have")
        let offline = OwnKeyBrain(setup: setup(.openai)) { _ in throw URLError(.notConnectedToInternet) }
        let outcome = try await offline.think(Self.messages, tools: [Self.tool])
        XCTAssertEqual(outcome, .unavailable(retryAfter: nil))
    }

    private final class Sent: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [URLRequest] = []
        var requests: [URLRequest] { lock.withLock { kept } }
        func add(_ request: URLRequest) { lock.withLock { kept.append(request) } }
    }
}
