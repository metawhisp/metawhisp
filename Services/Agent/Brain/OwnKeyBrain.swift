import Foundation

/// The brain on the user's own key (TASK-38; owner, 2026-12-02: on the user's own key the agent is open to everyone):
/// the provider the user chose in Settings, asked from this Mac with their key. Nothing of the errand goes to
/// MetaWhisp's server. A step's call must be the tool's, as on the server (`ServerBrain`): the model is made to call
/// it where the provider takes a forced call, and an answer that is not that call is no answer. The call costs the
/// errand nothing: it is the user's own money, and the errand's steps and time still bound it.
@MainActor
final class OwnKeyBrain: Brain {
    typealias Send = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    let setup: OwnKeySetup
    private let send: Send
    /// Whether a step's call is forced: until the provider answers 400 to one. Claude's newer models refuse a forced
    /// call (Anthropic's tool use guide, read 2026-12-03); they are then asked with the choice left to them.
    private var forces = true

    init(setup: OwnKeySetup, send: @escaping Send = { try await URLSession.shared.data(for: $0) }) {
        self.setup = setup
        self.send = send
    }

    func think(_ messages: [CDPValue], tools: [CDPValue]) async throws -> ProLLMClient.Outcome {
        let offered = Set(tools.compactMap { $0["function"]?["name"]?.string })
        var forced = forces && !offered.isEmpty
        while true {
            guard let request = Self.request(setup, messages: messages, tools: tools, forced: forced) else {
                return .notSent(.invalid)
            }
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await send(request)
            } catch {
                // Stopped or out of time is the caller's to tell; anything else is the provider not answering.
                return Task.isCancelled ? .timedOut : .unavailable(retryAfter: nil)
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if forced, status == 400 {
                // Asked once more with the choice left to the model, and so for the rest of the errand.
                forces = false
                forced = false
                continue
            }
            return Self.outcome(data, status: status, provider: setup.provider, offered: offered)
        }
    }

    /// OpenAI's own models call tools through its Responses API, the newer ones only there (OpenAI's function calling
    /// guide, read 2026-12-03); its text and every other provider's calls go to chat completions.
    private nonisolated static let openAIResponses = URL(string: "https://api.openai.com/v1/responses")!

    private nonisolated static func usesResponses(_ provider: LLMProvider, tools: Bool) -> Bool { provider == .openai && tools }

    /// What an unforced step's rules end with: the tool by its name.
    private nonisolated static func nudge(_ tool: String) -> String {
        "Answer by calling the \(tool) tool, once. Do not answer in text."
    }

    /// One call as the provider reads it: the chat completions every provider but Claude copies, OpenAI's Responses
    /// for its steps, or Claude's Messages. With a tool, the model is made to call it (`forced`), or — where the
    /// provider refuses that — left the choice, with the tool named in the rules.
    nonisolated static func request(_ setup: OwnKeySetup, messages: [CDPValue], tools: [CDPValue],
                                    forced: Bool = true) -> URLRequest? {
        let provider = setup.provider
        let tool = tools.first?["function"]?["name"]
        let rules = messages.filter { $0["role"]?.string == "system" }.compactMap { $0["content"]?.string }
            .joined(separator: "\n\n")
        // The rules of an unforced step name the tool.
        let told = tool?.string.flatMap { forced ? nil : (rules.isEmpty ? nudge($0) : rules + "\n\n" + nudge($0)) } ?? rules
        let spoken = messages.filter { $0["role"]?.string != "system" }
        var body: [String: CDPValue] = ["model": .string(setup.model)]
        var url = provider.chatEndpoint
        if provider.wireFormat == .anthropic {
            if !told.isEmpty { body["system"] = .string(told) }
            body["messages"] = .array(spoken)
            body["max_tokens"] = .number(Double(LLMProvider.outputTokenCap))
            if let tool {
                body["tools"] = .array(tools.compactMap { each -> CDPValue? in
                    guard let function = each["function"], let name = function["name"] else { return nil }
                    return ["name": name, "description": function["description"] ?? "",
                            "input_schema": function["parameters"] ?? ["type": "object"]]
                })
                body["tool_choice"] = forced ? ["type": "tool", "name": tool]
                    : ["type": "auto", "disable_parallel_tool_use": true]
            }
        } else if let tool, usesResponses(provider, tools: true) {
            url = openAIResponses
            if !told.isEmpty { body["instructions"] = .string(told) }
            body["input"] = .array(spoken)
            body["tools"] = .array(tools.compactMap { each -> CDPValue? in
                guard let function = each["function"], let name = function["name"] else { return nil }
                // Not strict: Responses would make every property required, and a step gives one action of many.
                return ["type": "function", "name": name, "description": function["description"] ?? "",
                        "parameters": function["parameters"] ?? ["type": "object"], "strict": false]
            })
            body["tool_choice"] = forced ? ["type": "function", "name": tool] : "auto"
        } else {
            body["messages"] = .array(told == rules ? messages : [["role": "system", "content": .string(told)]] + spoken)
            if provider == .openrouter { body["max_tokens"] = .number(Double(LLMProvider.outputTokenCap)) }
            if let tool {
                body["tools"] = .array(tools)
                body["tool_choice"] = forced ? ["type": "function", "function": ["name": tool]] : "auto"
            }
        }
        guard let text = try? CDPValue.object(body).encoded() else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 90
        provider.authorize(&request, key: setup.key)
        request.httpBody = Data(text.utf8)
        return request
    }

    /// The provider's answer as the brain reads it; `offered`: the names of the tools the call offered. With a tool
    /// offered, only its call is an answer — it names that tool, its arguments are an object, and it was not cut
    /// short — as the server checks its own models' answers. Without one, the answer is its text.
    nonisolated static func outcome(_ data: Data, status: Int, provider: LLMProvider, offered: Set<String>) -> ProLLMClient.Outcome {
        switch status {
        case 200..<300: break
        // The key was not taken: asked again, it is refused again.
        case 401, 403: return .refused(.noPro)
        // Too many calls now, or the provider is down: worth asking once more, later.
        case 429, 500...: return .unavailable(retryAfter: nil)
        default: return .invalid
        }
        guard let answer = try? CDPValue.decode(String(decoding: data, as: UTF8.self)) else { return .invalid }
        var text = "", calls: [ProLLMClient.ToolCall] = [], finish = "", input = 0, output = 0, cut = false
        if provider.wireFormat == .anthropic {
            let blocks = answer["content"]?.array ?? []
            text = blocks.filter { $0["type"]?.string == "text" }.compactMap { $0["text"]?.string }.joined()
            calls = blocks.filter { $0["type"]?.string == "tool_use" }.compactMap { block in
                guard let name = block["name"]?.string, let arguments = try? block["input"]?.encoded() else { return nil }
                return .init(id: block["id"]?.string ?? "", name: name, arguments: arguments)
            }
            finish = answer["stop_reason"]?.string ?? "end_turn"
            cut = finish == "max_tokens"
            input = answer["usage"]?["input_tokens"]?.int ?? 0
            output = answer["usage"]?["output_tokens"]?.int ?? 0
        } else if usesResponses(provider, tools: !offered.isEmpty) {
            let items = answer["output"]?.array ?? []
            text = items.filter { $0["type"]?.string == "message" }.flatMap { $0["content"]?.array ?? [] }
                .filter { $0["type"]?.string == "output_text" }.compactMap { $0["text"]?.string }.joined()
            calls = items.filter { $0["type"]?.string == "function_call" }.compactMap { item in
                guard let name = item["name"]?.string, let arguments = item["arguments"]?.string else { return nil }
                return .init(id: item["call_id"]?.string ?? item["id"]?.string ?? "", name: name, arguments: arguments)
            }
            finish = answer["status"]?.string ?? "completed"
            cut = finish != "completed"
            input = answer["usage"]?["input_tokens"]?.int ?? 0
            output = answer["usage"]?["output_tokens"]?.int ?? 0
        } else {
            guard let choice = answer["choices"]?.array?.first, let message = choice["message"] else { return .invalid }
            text = message["content"]?.string ?? ""
            calls = (message["tool_calls"]?.array ?? []).compactMap { call in
                guard let name = call["function"]?["name"]?.string else { return nil }
                let arguments = call["function"]?["arguments"]
                return .init(id: call["id"]?.string ?? "", name: name,
                             arguments: arguments?.string ?? ((try? arguments?.encoded()) ?? ""))
            }
            finish = choice["finish_reason"]?.string ?? "stop"
            cut = finish == "length"
            input = answer["usage"]?["prompt_tokens"]?.int ?? 0
            output = answer["usage"]?["completion_tokens"]?.int ?? 0
        }
        text = withoutThinking(text)
        if offered.isEmpty {
            guard !text.isEmpty else { return .invalid }
            return .answered(.init(text: text, toolCalls: [], finishReason: finish, inputTokens: input,
                                   outputTokens: output, costUSD: 0))
        }
        guard !cut, let call = calls.first(where: { offered.contains($0.name) }),
              (try? CDPValue.decode(call.arguments))?.object != nil else { return .invalid }
        return .answered(.init(text: text, toolCalls: [call], finishReason: finish, inputTokens: input,
                               outputTokens: output, costUSD: 0))
    }

    /// The text without a reasoning model's own thinking, which some providers send inside the answer.
    private nonisolated static func withoutThinking(_ text: String) -> String {
        text.replacingOccurrences(of: "<think>[\\s\\S]*?</think>", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
