import Foundation

/// The client for the user's own key: one request to the provider the user chose, in that provider's format
/// (`LLMProvider`), and its answer or its refusal read back.
actor OpenAIService {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    /// What a request learned about the key: the provider refused it (with its message), or took it (nil).
    typealias KeyReport = @Sendable (_ provider: LLMProvider, _ key: String, _ refusal: String?) async -> Void

    private let transport: Transport
    private let reportKey: KeyReport

    /// Settings shows what the last request learned about the key (`OwnKeyHealth`).
    static let liveKeyReport: KeyReport = { provider, key, refusal in
        await MainActor.run { OwnKeyHealth.shared.record(provider, key: key, refusedWith: refusal) }
    }

    init(transport: @escaping Transport = { request in
        try await URLSession.shared.data(for: request)
    }, reportKey: @escaping KeyReport = OpenAIService.liveKeyReport) {
        self.transport = transport
        self.reportKey = reportKey
    }

    /// Send a system+user prompt with the user's own key. Returns the assistant reply.
    func complete(system: String, user: String, setup: OwnKeySetup) async throws -> String {
        let provider = setup.provider
        let key = setup.key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            NSLog("[LLM] ❌ No API key for %@", provider.displayName)
            throw ProcessingError.noAPIKey
        }

        NSLog("[LLM] Sending to %@ (%@): keyLen=%d", provider.displayName, setup.model, key.count)
        let request = try provider.chatRequest(system: system, user: user, key: key, model: setup.model, stream: false)

        let start = CFAbsoluteTimeGetCurrent()
        let (data, httpResponse) = try await transport(request)
        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000

        if let http = httpResponse as? HTTPURLResponse {
            NSLog("[LLM] %@ HTTP %d (%.0fms)", provider.displayName, http.statusCode, elapsed)
            if http.statusCode != 200 {
                NSLog("[LLM] ❌ error body: %d bytes (content not logged)", data.count)
                let failure = Self.failure(status: http.statusCode, body: data, retryAfter: ProAdviceClient.retryAfterSeconds(http))
                if failure.isWrongKey, case let .http(_, message, _) = failure {
                    await reportKey(provider, key, message)
                }
                throw failure
            }
            await reportKey(provider, key, nil)
        }

        let text: String
        do {
            text = try provider.answerText(data)
        } catch {
            NSLog("[LLM] ❌ %@ answered with no text", provider.displayName)
            throw error
        }
        NSLog("[LLM] ✅ %@ returned %d chars in %.0fms", provider.displayName, text.count, elapsed)
        return text
    }

    /// A refusal as one error, its status read the same way for every provider.
    static func failure(status: Int, body: Data, retryAfter: TimeInterval?) -> ProcessingError {
        guard let message = LLMProvider.errorMessage(body) else {
            return .http(status: status, message: "HTTP \(status)", retryAfter: retryAfter)
        }
        return .http(status: Self.status(status, message: message), message: message, retryAfter: retryAfter)
    }

    /// ITER-075 step 1 (1.5) — OpenAI answers 429 "Request too large for … on
    /// tokens per min" when one request is over the key's per-minute limit.
    /// That request can never go through, so it reads as 413 (too large), not
    /// as a rate limit to wait out.
    /// TASK-30 — Gemini answers a wrong key with 400 "Please pass a valid API key"; it reads as 401, the status every
    /// other provider gives a wrong key, so a wrong key is one thing wherever it comes from.
    static func status(_ status: Int, message: String) -> Int {
        if status == 429 && message.localizedCaseInsensitiveContains("request too large") { return 413 }
        if status == 400 && message.localizedCaseInsensitiveContains("api key") { return 401 }
        return status
    }
}

// MARK: - Errors

enum ProcessingError: LocalizedError {
    case noAPIKey
    case apiError(String)
    /// ITER-075 step 1 (1.5) — a refusal from the service, with its HTTP
    /// status, so a caller can tell an outage from a request that failed.
    case http(status: Int, message: String, retryAfter: TimeInterval? = nil)
    case emptyResponse
    /// TASK-26 — the plan does not open it, or its limit is used up: the server's own words.
    case planRefused(String)

    var errorDescription: String? {
        switch self {
        case .noAPIKey: "API key not set. Add it in Settings."
        case .apiError(let msg): "LLM error: \(msg)"
        case .http(_, let msg, _): "LLM error: \(msg)"
        case .emptyResponse: "Empty response from LLM."
        case .planRefused(let words): words
        }
    }

    /// TASK-30 — the provider did not take the key: wrong, revoked or expired.
    var isWrongKey: Bool {
        if case .http(401, _, _) = self { return true }
        return false
    }
}
