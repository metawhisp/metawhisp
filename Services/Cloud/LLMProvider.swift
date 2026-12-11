import Foundation

/// A text model provider the user connects with their own key (TASK-30). The order is the order Settings shows.
/// The stored values `openai` and `cerebras` are the two the app had before, so existing users keep their choice.
enum LLMProvider: String, CaseIterable, Identifiable, Sendable {
    case openai
    case anthropic
    case gemini
    case groq
    case cerebras
    case openrouter
    case aimlapi

    var id: String { rawValue }

    /// The provider a stored choice names. A value the app does not know reads as OpenAI, the provider the app always
    /// defaulted to. What reads the choice off the main actor reads it through here too.
    init(stored raw: String?) { self = raw.flatMap(Self.init(rawValue:)) ?? .openai }

    var displayName: String {
        switch self {
        case .openai: "OpenAI"
        case .anthropic: "Claude"
        case .gemini: "Gemini"
        case .groq: "Groq"
        case .cerebras: "Cerebras"
        case .openrouter: "OpenRouter"
        case .aimlapi: "AIMLAPI"
        }
    }

    /// The model a provider starts on until the user picks another, each one in that provider's own list on
    /// 2026-12-02. OpenAI keeps the model its users have had; Cerebras retired the one the app used to send.
    var defaultModel: String {
        switch self {
        case .openai: "gpt-4o-mini"
        case .anthropic: "claude-haiku-5-5"
        case .gemini: "gemini-3.1-flash-lite"
        case .groq: "openai/gpt-oss-120b"
        case .cerebras: "gpt-oss-120b"
        case .openrouter: "openai/gpt-4o-mini"
        case .aimlapi: "openai/gpt-4o-mini"
        }
    }

    /// The two request formats: Claude's Messages API, and the chat completions every other provider copies.
    enum WireFormat: Sendable { case openAICompatible, anthropic }

    var wireFormat: WireFormat { self == .anthropic ? .anthropic : .openAICompatible }

    var chatEndpoint: URL {
        switch self {
        case .openai: URL(string: "https://api.openai.com/v1/chat/completions")!
        case .anthropic: URL(string: "https://api.anthropic.com/v1/messages")!
        case .gemini: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions")!
        case .groq: URL(string: "https://api.groq.com/openai/v1/chat/completions")!
        case .cerebras: URL(string: "https://api.cerebras.ai/v1/chat/completions")!
        case .openrouter: URL(string: "https://openrouter.ai/api/v1/chat/completions")!
        case .aimlapi: URL(string: "https://api.aimlapi.com/v1/chat/completions")!
        }
    }

    /// The output ceiling, sent only where it is needed: Claude requires one, and OpenRouter reserves credit for a
    /// model's whole output when none is sent. The others get none: the field's name and its limit differ by model.
    static let outputTokenCap = 16_000

    /// The Messages API version Claude's requests name. It refuses any sampling setting, so none is sent anywhere.
    static let anthropicVersion = "2026-10-21"

    /// One request for one answer, or for a stream of it. No sampling setting is sent: newer models of several
    /// providers refuse one (OpenAI's GPT-5 and later, Claude on this API version) or ignore it (Gemini 3.6 and later).
    func chatRequest(system: String, user: String, key: String, model: String, stream: Bool) throws -> URLRequest {
        var request = URLRequest(url: chatEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 60
        authorize(&request, key: key)
        var body: [String: Any]
        switch wireFormat {
        case .openAICompatible:
            body = ["model": model,
                    "messages": [["role": "system", "content": system], ["role": "user", "content": user]]]
            if self == .openrouter { body["max_tokens"] = Self.outputTokenCap }
        case .anthropic:
            body = ["model": model, "max_tokens": Self.outputTokenCap, "system": system,
                    "messages": [["role": "user", "content": user]]]
        }
        if stream { body["stream"] = true }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// The key, the way this provider reads it.
    func authorize(_ request: inout URLRequest, key: String) {
        switch wireFormat {
        case .openAICompatible:
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        case .anthropic:
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue(Self.anthropicVersion, forHTTPHeaderField: "anthropic-version")
        }
    }

    /// The answer's text: the first choice's message, or Claude's text blocks (a thinking block is not the answer).
    /// No text — a refusal, or a reasoning model that spent its budget thinking — is an empty answer.
    func answerText(_ data: Data) throws -> String {
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let text: String?
        switch wireFormat {
        case .openAICompatible:
            let choices = object?["choices"] as? [[String: Any]]
            text = (choices?.first?["message"] as? [String: Any])?["content"] as? String
        case .anthropic:
            let blocks = object?["content"] as? [[String: Any]] ?? []
            text = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
        }
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { throw ProcessingError.emptyResponse }
        return trimmed
    }

    // MARK: - The key check and the model list

    /// A request that tells whether the provider takes the key and spends no tokens. Most providers' model list
    /// needs the key, so it is the check and the list at once; OpenRouter and AIMLAPI publish their lists, so their
    /// own key endpoints check the key.
    func keyCheckRequest(key: String) -> URLRequest {
        let url: URL = switch self {
        case .openai: URL(string: "https://api.openai.com/v1/models")!
        case .anthropic: URL(string: "https://api.anthropic.com/v1/models?limit=1000")!
        case .gemini: URL(string: "https://generativelanguage.googleapis.com/v1beta/openai/models")!
        case .groq: URL(string: "https://api.groq.com/openai/v1/models")!
        case .cerebras: URL(string: "https://api.cerebras.ai/v1/models")!
        case .openrouter: URL(string: "https://openrouter.ai/api/v1/key")!
        case .aimlapi: URL(string: "https://api.aimlapi.com/v2/billing")!
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        authorize(&request, key: key)
        return request
    }

    /// The public model list, for the providers whose key check is not the list.
    var publicModelListURL: URL? {
        switch self {
        case .openrouter: URL(string: "https://openrouter.ai/api/v1/models")!
        case .aimlapi: URL(string: "https://api.aimlapi.com/models")!
        default: nil
        }
    }

    /// Words in a model id that mark a model which does not write text: speech, images, embeddings, moderation.
    private static let notTextModelWords = ["embed", "whisper", "tts", "transcribe", "dall-e", "image", "moderation",
                                            "audio", "realtime", "guard", "orpheus", "sora", "rerank"]

    /// The text models in a provider's model list, sorted, each once. The list only helps the user pick: a model
    /// not in it can still be typed.
    func modelIDs(fromList data: Data) -> [String] {
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let items = object?["data"] as? [[String: Any]] ?? []
        var ids = Set<String>()
        for item in items {
            guard var id = item["id"] as? String, !id.isEmpty else { continue }
            switch self {
            case .openrouter:
                // Batch-only ids answer only the batch endpoint.
                if id.hasSuffix(":batch") { continue }
                let output = (item["architecture"] as? [String: Any])?["output_modalities"] as? [String]
                if let output, !output.contains("text") { continue }
            case .aimlapi:
                if let type = item["type"] as? String, type != "openai/chat-completions" { continue }
            case .groq:
                if item["active"] as? Bool == false { continue }
            case .gemini:
                if id.hasPrefix("models/") { id.removeFirst("models/".count) }
            default:
                break
            }
            let lowered = id.lowercased()
            if Self.notTextModelWords.contains(where: { lowered.contains($0) }) { continue }
            ids.insert(id)
        }
        return ids.sorted()
    }

    /// The message in a provider's error body: `error.message` (OpenAI-compatible providers, Claude, AIMLAPI), a
    /// top-level `message` (Cerebras), the first element's (Gemini wraps its error in an array).
    static func errorMessage(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        guard let dict = (object as? [String: Any]) ?? (object as? [[String: Any]])?.first else { return nil }
        if let error = dict["error"] as? [String: Any], let message = error["message"] as? String { return message }
        if let message = dict["error"] as? String { return message }
        return dict["message"] as? String
    }
}

/// The model the user picked per provider, kept as one JSON object of provider to model in a setting. A provider
/// without a pick, or with a blank one, uses its default.
enum LLMModelChoices {
    static func model(for provider: LLMProvider, in raw: String) -> String {
        let picked = choices(raw)[provider.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return picked.isEmpty ? provider.defaultModel : picked
    }

    static func setting(_ model: String, for provider: LLMProvider, in raw: String) -> String {
        var map = choices(raw)
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        map[provider.rawValue] = trimmed.isEmpty ? nil : trimmed
        guard let data = try? JSONSerialization.data(withJSONObject: map, options: [.sortedKeys]) else { return raw }
        return String(decoding: data, as: UTF8.self)
    }

    private static func choices(_ raw: String) -> [String: String] {
        (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: String] ?? [:]
    }
}

/// What a request with the user's own key needs: the provider they chose, its key, and its model. The key is never
/// logged.
struct OwnKeySetup: Equatable, Sendable {
    let provider: LLMProvider
    let key: String
    let model: String
}

extension OwnKeySetup: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// For logs, failure messages and dumps: never the key.
    var description: String { "\(provider.displayName) (\(model))" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["provider": provider, "model": model]) }
}
