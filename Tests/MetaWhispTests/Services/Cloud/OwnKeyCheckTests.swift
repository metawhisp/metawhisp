import XCTest
@testable import MetaWhisp

/// TASK-30 — a key is checked without spending tokens, the provider's models come with it, and a refused key is
/// one clear state in Settings: when it is saved, and when a later request is refused.
@MainActor
final class OwnKeyCheckTests: XCTestCase {

    nonisolated private static func reply(_ request: URLRequest, _ status: Int, _ body: String) -> (Data, URLResponse) {
        (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    // MARK: - The check request

    func testTheCheckAsksEachProviderWithItsOwnKeyHeader() {
        let urls: [LLMProvider: String] = [
            .openai: "https://api.openai.com/v1/models",
            .anthropic: "https://api.anthropic.com/v1/models?limit=1000",
            .gemini: "https://generativelanguage.googleapis.com/v1beta/openai/models",
            .groq: "https://api.groq.com/openai/v1/models",
            .cerebras: "https://api.cerebras.ai/v1/models",
            .openrouter: "https://openrouter.ai/api/v1/key",
            .aimlapi: "https://api.aimlapi.com/v2/billing",
        ]
        for (provider, url) in urls {
            let request = provider.keyCheckRequest(key: "test-key")
            XCTAssertEqual(request.url?.absoluteString, url, "\(provider)")
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody, "\(provider): a check sends no prompt")
            if provider == .anthropic {
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "test-key")
                XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), LLMProvider.anthropicVersion)
            } else {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key", "\(provider)")
            }
        }
    }

    // MARK: - The model list

    func testOpenAIsListKeepsTheTextModels() {
        let list = #"{"object":"list","data":[{"id":"gpt-4o-mini","object":"model"},{"id":"whisper-1"},{"id":"tts-1-hd"},{"id":"text-embedding-3-small"},{"id":"dall-e-3"},{"id":"gpt-6-luna"},{"id":"omni-moderation-latest"},{"id":"gpt-4o-mini"}]}"#
        XCTAssertEqual(LLMProvider.openai.modelIDs(fromList: Data(list.utf8)), ["gpt-4o-mini", "gpt-6-luna"])
    }

    func testGeminiIdsLoseTheModelsPrefix() {
        let list = #"{"object":"list","data":[{"id":"models/gemini-3.1-flash-lite","object":"model"},{"id":"models/gemini-embedding-001"},{"id":"gemini-4-hydrogen"}]}"#
        XCTAssertEqual(LLMProvider.gemini.modelIDs(fromList: Data(list.utf8)), ["gemini-3.1-flash-lite", "gemini-4-hydrogen"])
    }

    func testGroqSkipsInactiveAndSpeechModels() {
        let list = #"{"data":[{"id":"openai/gpt-oss-120b","active":true},{"id":"whisper-large-v3","active":true},{"id":"canopylabs/orpheus-v1-english","active":true},{"id":"old-model","active":false},{"id":"llama-3.3-70b-versatile","active":true}]}"#
        XCTAssertEqual(LLMProvider.groq.modelIDs(fromList: Data(list.utf8)), ["llama-3.3-70b-versatile", "openai/gpt-oss-120b"])
    }

    func testOpenRouterSkipsBatchOnlyAndNonTextModels() {
        let list = #"{"data":[{"id":"openai/gpt-4o-mini","architecture":{"output_modalities":["text"]}},{"id":"openai/gpt-4o-mini:batch","architecture":{"output_modalities":["text"]}},{"id":"google/gemini-3.1-flash-lite-image","architecture":{"output_modalities":["image","text"]}},{"id":"some/voice","architecture":{"output_modalities":["audio"]}},{"id":"anthropic/claude-haiku-5.5","architecture":{"output_modalities":["text"]}}]}"#
        XCTAssertEqual(LLMProvider.openrouter.modelIDs(fromList: Data(list.utf8)),
                       ["anthropic/claude-haiku-5.5", "openai/gpt-4o-mini"])
    }

    func testAIMLAPIKeepsOnlyChatCompletionModelsOnce() {
        let list = #"{"object":"list","data":[{"id":"openai/gpt-4o-mini","type":"openai/chat-completions"},{"id":"openai/gpt-4o-mini","type":"openai/responses/submit"},{"id":"anthropic/claude-haiku-5-5","type":"anthropic/messages"},{"id":"flux/dev","type":"openai/image-generations"},{"id":"openai/gpt-audio","type":"openai/chat-completions"},{"id":"openai/gpt-oss-120b","type":"openai/chat-completions"}]}"#
        XCTAssertEqual(LLMProvider.aimlapi.modelIDs(fromList: Data(list.utf8)), ["openai/gpt-4o-mini", "openai/gpt-oss-120b"])
    }

    // MARK: - The check

    func testAGoodKeyBringsTheModelList() async {
        let result = await OwnKeyCheck.run(provider: .anthropic, key: "good-key") { request in
            Self.reply(request, 200, #"{"data":[{"type":"model","id":"claude-haiku-5-5"},{"type":"model","id":"claude-opus-5-5"}],"has_more":false}"#)
        }
        XCTAssertEqual(result, .accepted(models: ["claude-haiku-5-5", "claude-opus-5-5"]))
    }

    /// OpenRouter's key endpoint checks the key; its public list gives the models.
    func testOpenRouterChecksTheKeyThenReadsThePublicList() async {
        let asked = RequestLog()
        let result = await OwnKeyCheck.run(provider: .openrouter, key: "good-key") { request in
            asked.append(request)
            if request.url?.path == "/api/v1/key" { return Self.reply(request, 200, #"{"data":{"label":"x","limit":null}}"#) }
            return Self.reply(request, 200, #"{"data":[{"id":"openai/gpt-4o-mini","architecture":{"output_modalities":["text"]}}]}"#)
        }
        XCTAssertEqual(result, .accepted(models: ["openai/gpt-4o-mini"]))
        XCTAssertEqual(asked.requests.map { $0.url?.absoluteString }, ["https://openrouter.ai/api/v1/key",
                                                                     "https://openrouter.ai/api/v1/models"])
        XCTAssertNil(asked.requests[1].value(forHTTPHeaderField: "Authorization"), "the public list gets no key")
    }

    func testAWrongKeyIsRejectedForEveryProviderIncludingGeminis400() async {
        let answers: [LLMProvider: (Int, String)] = [
            .openai: (401, #"{"error":{"message":"Incorrect API key provided","code":"invalid_api_key"}}"#),
            .anthropic: (401, #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#),
            .gemini: (400, #"{"error":{"code":400,"message":"Please pass a valid API key","status":"INVALID_ARGUMENT"}}"#),
            .groq: (401, #"{"error":{"message":"Invalid API Key","code":"invalid_api_key"}}"#),
            .cerebras: (401, #"{"message":"Wrong API Key","type":"invalid_request_error","code":"wrong_api_key"}"#),
            .openrouter: (401, #"{"error":{"message":"Missing Authentication header","code":401}}"#),
            .aimlapi: (401, #"{"title":"Unauthorized","status":401,"message":"This request requires a valid API key."}"#),
        ]
        for (provider, (status, body)) in answers {
            let result = await OwnKeyCheck.run(provider: provider, key: "made-up-key") { Self.reply($0, status, body) }
            guard case .rejected = result else { return XCTFail("\(provider): \(result)") }
        }
    }

    /// No credit is not a wrong key.
    func testAnAccountWithoutCreditIsNotAWrongKey() async {
        let result = await OwnKeyCheck.run(provider: .aimlapi, key: "good-key") {
            Self.reply($0, 403, #"{"status":403,"message":"You've run out of credits."}"#)
        }
        XCTAssertEqual(result, .unreachable(message: "You've run out of credits."))
    }

    func testNoNetworkIsNotAWrongKey() async {
        let result = await OwnKeyCheck.run(provider: .groq, key: "good-key") { _ in throw URLError(.notConnectedToInternet) }
        guard case .unreachable = result else { return XCTFail("\(result)") }
    }

    // MARK: - What Settings shows

    func testSettingsShowsTheCheckForTheKeyItWasMadeFor() async {
        let health = OwnKeyHealth { request in
            let good = request.value(forHTTPHeaderField: "Authorization") == "Bearer good-key"
            return Self.reply(request, good ? 200 : 401, good ? #"{"data":[{"id":"gpt-4o-mini"}]}"# : #"{"error":{"message":"Incorrect API key provided"}}"#)
        }
        XCTAssertEqual(health.state(for: .openai, key: "good-key"), .unchecked)
        await health.check(.openai, key: "good-key")
        XCTAssertEqual(health.state(for: .openai, key: "good-key"), .accepted)
        XCTAssertEqual(health.models(for: .openai, key: "good-key"), ["gpt-4o-mini"])
        XCTAssertEqual(health.state(for: .openai, key: "another-key"), .unchecked, "a new key is not the checked one")
        await health.check(.openai, key: "bad-key")
        XCTAssertEqual(health.state(for: .openai, key: "bad-key"), .rejected(message: "Incorrect API key provided"))
    }

    /// A key that worked and then expired shows as refused once a request is refused, and as fine again once one
    /// goes through.
    func testARefusedRequestShowsInSettings() {
        let health = OwnKeyHealth { _ in throw URLError(.cancelled) }
        health.record(.anthropic, key: "key-1", refusedWith: "invalid x-api-key")
        XCTAssertEqual(health.state(for: .anthropic, key: "key-1"), .rejected(message: "invalid x-api-key"))
        health.record(.anthropic, key: "key-1", refusedWith: nil)
        XCTAssertEqual(health.state(for: .anthropic, key: "key-1"), .accepted)
    }

    /// Codex review 1, P1: a request sent with the old key that ends while the new key is being checked says nothing
    /// about the new key, and the new key's check is not lost.
    func testAnOldKeysLateRefusalDoesNotTouchTheNewKeysCheck() async {
        let gate = CheckGate()
        let health = OwnKeyHealth { request in
            await gate.wait()
            return Self.reply(request, 200, #"{"data":[{"id":"gpt-4o-mini"}]}"#)
        }
        let check = Task { await health.check(.openai, key: "new-key") }
        await gate.reached()
        health.record(.openai, key: "old-key", refusedWith: "Incorrect API key provided")
        XCTAssertEqual(health.state(for: .openai, key: "new-key"), .checking)
        await gate.open()
        await check.value
        XCTAssertEqual(health.state(for: .openai, key: "new-key"), .accepted)
        XCTAssertEqual(health.state(for: .openai, key: "old-key"), .rejected(message: "Incorrect API key provided"))
    }

    /// Codex review 1, P1: a request refused while the same key is being checked is not hidden by the check's answer.
    func testARefusalDuringTheCheckIsNotHiddenByIt() async {
        for answer in [(200, #"{"data":[{"id":"gpt-4o-mini"}]}"#), (503, #"{"error":{"message":"down"}}"#)] {
            let gate = CheckGate()
            let health = OwnKeyHealth { request in
                await gate.wait()
                return Self.reply(request, answer.0, answer.1)
            }
            let check = Task { await health.check(.openai, key: "key-1") }
            await gate.reached()
            health.record(.openai, key: "key-1", refusedWith: "revoked")
            XCTAssertEqual(health.state(for: .openai, key: "key-1"), .rejected(message: "revoked"))
            await gate.open()
            await check.value
            XCTAssertEqual(health.state(for: .openai, key: "key-1"), .rejected(message: "revoked"), "check said \(answer.0)")
        }
    }

    /// The other way round: a request taken while the key is being checked does not hide the check's refusal.
    func testACheckThatRefusesIsNotHiddenByAnEarlierTakenRequest() async {
        let gate = CheckGate()
        let health = OwnKeyHealth { request in
            await gate.wait()
            return Self.reply(request, 401, #"{"error":{"message":"revoked"}}"#)
        }
        let check = Task { await health.check(.openai, key: "key-1") }
        await gate.reached()
        health.record(.openai, key: "key-1", refusedWith: nil)
        await gate.open()
        await check.value
        XCTAssertEqual(health.state(for: .openai, key: "key-1"), .rejected(message: "revoked"))
    }

    /// Codex review 1, P2: a key a request already showed to work still gets its provider's models when Settings opens,
    /// a check that could not reach the provider is tried again, and a refused key waits for a new one.
    func testWhatSettingsChecksWhenItOpens() async {
        let answers = AnswerBox((200, #"{"data":[{"id":"gpt-4o-mini"}]}"#))
        let health = OwnKeyHealth { Self.reply($0, answers.value.0, answers.value.1) }
        XCTAssertTrue(health.needsCheck(.openai, key: "k"))
        health.record(.openai, key: "k", refusedWith: nil)
        XCTAssertTrue(health.needsCheck(.openai, key: "k"), "its models were never loaded")
        await health.check(.openai, key: "k")
        XCTAssertEqual(health.models(for: .openai, key: "k"), ["gpt-4o-mini"])
        XCTAssertFalse(health.needsCheck(.openai, key: "k"))

        answers.value = (503, #"{"error":{"message":"down"}}"#)
        await health.check(.groq, key: "k")
        XCTAssertEqual(health.state(for: .groq, key: "k"), .unreachable(message: "down"))
        XCTAssertTrue(health.needsCheck(.groq, key: "k"), "not reached: tried again")
        answers.value = (200, #"{"data":[{"id":"openai/gpt-oss-120b"}]}"#)
        await health.check(.groq, key: "k")
        XCTAssertEqual(health.state(for: .groq, key: "k"), .accepted)

        answers.value = (401, #"{"error":{"message":"bad"}}"#)
        await health.check(.cerebras, key: "k")
        XCTAssertFalse(health.needsCheck(.cerebras, key: "k"))
    }

    /// Codex review 2, P2: a check outlives the Settings visit that started it, and coming back does not start another.
    func testACheckOutlivesTheVisitThatStartedIt() async {
        let gate = CheckGate()
        let asked = RequestLog()
        let health = OwnKeyHealth { request in
            asked.append(request)
            await gate.wait()
            try Task.checkCancellation()
            return Self.reply(request, 200, #"{"data":[{"id":"gpt-4o-mini"}]}"#)
        }
        let visit = Task { health.checkIfNeeded(.openai, key: "k") }
        await gate.reached()
        visit.cancel()
        health.checkIfNeeded(.openai, key: "k")
        await gate.open()
        for _ in 0..<200 where health.state(for: .openai, key: "k") == .checking {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(health.state(for: .openai, key: "k"), .accepted)
        XCTAssertEqual(health.models(for: .openai, key: "k"), ["gpt-4o-mini"])
        XCTAssertEqual(asked.requests.count, 1)
    }

    /// Codex review 3, P2: a request that goes through while the key is being checked does not start a second check,
    /// and the first one's answer is kept.
    func testATakenRequestDuringTheCheckStartsNoSecondOne() async {
        let gate = CheckGate()
        let asked = RequestLog()
        let health = OwnKeyHealth { request in
            asked.append(request)
            await gate.wait()
            return Self.reply(request, 200, #"{"data":[{"id":"gpt-4o-mini"}]}"#)
        }
        health.checkIfNeeded(.openai, key: "k")
        await gate.reached()
        health.record(.openai, key: "k", refusedWith: nil)
        health.checkIfNeeded(.openai, key: "k")
        await gate.open()
        for _ in 0..<200 where health.models(for: .openai, key: "k").isEmpty {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(health.models(for: .openai, key: "k"), ["gpt-4o-mini"])
        XCTAssertEqual(health.state(for: .openai, key: "k"), .accepted)
        XCTAssertEqual(asked.requests.count, 1)
    }

    /// Codex review 3, P2: a refusal that lands before the scheduled check begins is not replaced by a check that
    /// reached nobody.
    func testARefusalBeforeTheScheduledCheckBeginsIsKept() async {
        let gate = CheckGate()
        let health = OwnKeyHealth { _ in
            await gate.wait()
            throw URLError(.timedOut)
        }
        health.checkIfNeeded(.openai, key: "k")
        health.record(.openai, key: "k", refusedWith: "revoked")
        await gate.reached()
        XCTAssertEqual(health.state(for: .openai, key: "k"), .rejected(message: "revoked"))
        await gate.open()
        for _ in 0..<20 { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(health.state(for: .openai, key: "k"), .rejected(message: "revoked"))
    }

    /// A check that reached nobody says nothing about a key a request just showed to work.
    func testAnUnreachedCheckDoesNotHideATakenRequest() async {
        let gate = CheckGate()
        let health = OwnKeyHealth { _ in
            await gate.wait()
            throw URLError(.timedOut)
        }
        let check = Task { await health.check(.openai, key: "k") }
        await gate.reached()
        health.record(.openai, key: "k", refusedWith: nil)
        await gate.open()
        await check.value
        XCTAssertEqual(health.state(for: .openai, key: "k"), .accepted)
        XCTAssertTrue(health.needsCheck(.openai, key: "k"), "its models are still not loaded")
    }

    /// Codex review 2, P2: each key keeps its own model list, so going back to a checked key shows that key's models.
    func testEachKeyKeepsItsOwnModels() async {
        let health = OwnKeyHealth { request in
            let first = request.value(forHTTPHeaderField: "Authorization") == "Bearer key-a"
            return Self.reply(request, 200, first ? #"{"data":[{"id":"model-a"}]}"# : #"{"data":[{"id":"model-b"}]}"#)
        }
        await health.check(.openai, key: "key-a")
        await health.check(.openai, key: "key-b")
        XCTAssertEqual(health.models(for: .openai, key: "key-a"), ["model-a"])
        XCTAssertEqual(health.models(for: .openai, key: "key-b"), ["model-b"])
        XCTAssertEqual(health.models(for: .openai, key: "key-c"), [])
        XCTAssertFalse(health.needsCheck(.openai, key: "key-a"))
    }

    /// Choosing the stored provider instead of Pro starts its check: the task's identity changes with it.
    func testLeavingProStartsTheCheck() {
        let inUse = MainSettingsView.ownKeyCheckID(provider: "openai", key: "k", inUse: true)
        XCTAssertNotEqual(inUse, MainSettingsView.ownKeyCheckID(provider: "openai", key: "k", inUse: false))
        XCTAssertNotEqual(inUse, MainSettingsView.ownKeyCheckID(provider: "groq", key: "k", inUse: true))
        XCTAssertNotEqual(inUse, MainSettingsView.ownKeyCheckID(provider: "openai", key: "k2", inUse: true))
        XCTAssertEqual(inUse, MainSettingsView.ownKeyCheckID(provider: "openai", key: "k", inUse: true))
    }

    /// The client tells Settings what a request learned about the key.
    func testTheClientReportsARefusedAndATakenKey() async throws {
        let reports = ReportLog()
        let refused = OpenAIService(transport: { Self.reply($0, 401, #"{"error":{"message":"Invalid API Key"}}"#) },
                                    reportKey: { provider, key, refusal in reports.append("\(provider.rawValue)|\(key)|\(refusal ?? "taken")") })
        _ = try? await refused.complete(system: "s", user: "u", setup: OwnKeySetup(provider: .groq, key: "k1", model: "m"))
        let taken = OpenAIService(transport: { Self.reply($0, 200, #"{"choices":[{"message":{"content":"ok"}}]}"#) },
                                  reportKey: { provider, key, refusal in reports.append("\(provider.rawValue)|\(key)|\(refusal ?? "taken")") })
        _ = try await taken.complete(system: "s", user: "u", setup: OwnKeySetup(provider: .groq, key: "k1", model: "m"))
        let rateLimited = OpenAIService(transport: { Self.reply($0, 429, #"{"error":{"message":"Rate limit"}}"#) },
                                        reportKey: { provider, key, refusal in reports.append("\(provider.rawValue)|\(key)|\(refusal ?? "taken")") })
        _ = try? await rateLimited.complete(system: "s", user: "u", setup: OwnKeySetup(provider: .groq, key: "k1", model: "m"))
        XCTAssertEqual(reports.values, ["groq|k1|Invalid API Key", "groq|k1|taken"], "a rate limit says nothing about the key")
    }
}

private final class ReportLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ value: String) { lock.withLock { stored.append(value) } }
    var values: [String] { lock.withLock { stored } }
}

/// Holds a fake provider's answer until the test lets it go.
private actor CheckGate {
    private var isOpen = false
    private var wasReached = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var watching: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        wasReached = true
        watching.forEach { $0.resume() }
        watching = []
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func reached() async {
        if wasReached { return }
        await withCheckedContinuation { watching.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

private final class AnswerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (Int, String)
    init(_ value: (Int, String)) { stored = value }
    var value: (Int, String) {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
