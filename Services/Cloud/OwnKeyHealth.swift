import Foundation

/// TASK-30 — whether a provider takes the user's key, and the models it offers, checked without spending tokens.
enum OwnKeyCheck {
    enum Result: Equatable {
        case accepted(models: [String])
        /// The provider refused the key: wrong, revoked or expired.
        case rejected(message: String)
        /// No answer about the key: no network, the provider down, an account without credit.
        case unreachable(message: String)
    }

    static func run(provider: LLMProvider, key: String,
                    transport: OpenAIService.Transport = { try await URLSession.shared.data(for: $0) }) async -> Result {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return .rejected(message: "No key") }
        do {
            let (data, response) = try await transport(provider.keyCheckRequest(key: key))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                let failure = OpenAIService.failure(status: status, body: data, retryAfter: nil)
                guard case let .http(_, message, _) = failure else { return .unreachable(message: "HTTP \(status)") }
                return failure.isWrongKey ? .rejected(message: message) : .unreachable(message: message)
            }
            guard let listURL = provider.publicModelListURL else {
                return .accepted(models: provider.modelIDs(fromList: data))
            }
            // The key is good; a list that cannot be read leaves the picker empty, not the key refused.
            var listRequest = URLRequest(url: listURL)
            listRequest.timeoutInterval = 20
            let list = try? await transport(listRequest)
            return .accepted(models: list.map { provider.modelIDs(fromList: $0.0) } ?? [])
        } catch {
            return .unreachable(message: error.localizedDescription)
        }
    }
}

/// TASK-30 — what Settings says about each provider's key: checked when it is saved, and told by every request
/// that the key was refused (or taken again), so a key that expires later shows in Settings too. Each key has its own
/// state, under a fingerprint of it and never the key itself, so a late answer about an old key cannot touch the new
/// one. A refusal is never hidden by an answer that was asked for before it.
@MainActor
final class OwnKeyHealth: ObservableObject {
    static let shared = OwnKeyHealth()

    enum State: Equatable {
        case unchecked
        case checking
        case accepted
        case rejected(message: String)
        case unreachable(message: String)
    }

    private struct KeyID: Hashable {
        let provider: LLMProvider
        let fingerprint: Int

        init(_ provider: LLMProvider, _ key: String) {
            self.provider = provider
            fingerprint = key.trimmingCharacters(in: .whitespacesAndNewlines).hashValue
        }
    }

    /// What is known about each key. Whether a check of it runs is kept apart (`running`), so neither hides the other.
    @Published private var verdicts: [KeyID: State] = [:]
    /// The keys being checked now, one check each.
    @Published private var running: Set<KeyID> = []
    @Published private var models: [KeyID: [String]] = [:]
    /// How many refusals requests reported for a key: a check asked before one does not hide it.
    private var refusals: [KeyID: Int] = [:]

    private let transport: OpenAIService.Transport

    init(transport: @escaping OpenAIService.Transport = { try await URLSession.shared.data(for: $0) }) {
        self.transport = transport
    }

    func state(for provider: LLMProvider, key: String) -> State {
        let id = KeyID(provider, key)
        switch verdicts[id] {
        case .accepted?, .rejected?: return verdicts[id] ?? .unchecked
        default: return running.contains(id) ? .checking : verdicts[id] ?? .unchecked
        }
    }

    /// The provider's text models, as this key's check listed them.
    func models(for provider: LLMProvider, key: String) -> [String] {
        models[KeyID(provider, key)] ?? []
    }

    /// Whether Settings should check this key now: never checked, not reached last time, or taken by a request
    /// before its models were loaded. A refused key waits for a new one.
    func needsCheck(_ provider: LLMProvider, key: String) -> Bool {
        guard !running.contains(KeyID(provider, key)) else { return false }
        return switch state(for: provider, key: key) {
        case .unchecked, .unreachable: true
        case .accepted: models(for: provider, key: key).isEmpty
        case .checking, .rejected: false
        }
    }

    /// Settings' check. It is this store's own work, so leaving Settings does not cut it off; its requests time out.
    func checkIfNeeded(_ provider: LLMProvider, key: String) {
        guard needsCheck(provider, key: key) else { return }
        let id = KeyID(provider, key)
        running.insert(id)
        let refusedBefore = refusals[id] ?? 0
        Task { await run(id, key: key, refusedBefore: refusedBefore) }
    }

    /// Checks the key and loads its models. A check already running is the one that counts.
    func check(_ provider: LLMProvider, key: String) async {
        let id = KeyID(provider, key)
        guard running.insert(id).inserted else { return }
        await run(id, key: key, refusedBefore: refusals[id] ?? 0)
    }

    private func run(_ id: KeyID, key: String, refusedBefore: Int) async {
        let result = await OwnKeyCheck.run(provider: id.provider, key: key, transport: transport)
        running.remove(id)
        switch result {
        case .rejected(let message):
            verdicts[id] = .rejected(message: message)
        case .accepted(let list):
            if !list.isEmpty { models[id] = list }
            // Asked before a refusal a request then got: the refusal stands.
            if refusals[id] ?? 0 == refusedBefore { verdicts[id] = .accepted }
        case .unreachable(let message):
            // Nobody answered about the key: what a request learned meanwhile stands.
            switch verdicts[id] {
            case .accepted?, .rejected?: break
            default: verdicts[id] = .unreachable(message: message)
            }
        }
        NSLog("[OwnKey] %@ key check: %@", id.provider.displayName,
              Self.logName(verdicts[id] ?? .unchecked))
    }

    /// A request's answer about the key: refused, or taken.
    func record(_ provider: LLMProvider, key: String, refusedWith message: String?) {
        let id = KeyID(provider, key)
        if message != nil { refusals[id, default: 0] += 1 }
        let next: State = message.map { .rejected(message: $0) } ?? .accepted
        if verdicts[id] != next { verdicts[id] = next }
    }

    private static func logName(_ state: State) -> String {
        switch state {
        case .unchecked: "unchecked"
        case .checking: "checking"
        case .accepted: "accepted"
        case .rejected: "rejected"
        case .unreachable: "unreachable"
        }
    }
}
