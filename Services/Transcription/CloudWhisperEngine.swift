import Foundation

/// Cloud transcription provider configuration.
enum CloudTranscriptionProvider: String, CaseIterable, Identifiable {
    case groq = "groq"
    case openai = "openai"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .groq: "Groq"
        case .openai: "OpenAI"
        }
    }

    var subtitle: String {
        switch self {
        case .groq: "Whisper large-v3-turbo · free tier · fastest"
        case .openai: "GPT Transcribe · $0.0045/min · reliable"
        }
    }

    var endpoint: URL {
        switch self {
        case .groq: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!
        case .openai: URL(string: "https://api.openai.com/v1/audio/transcriptions")!
        }
    }

    var model: String {
        switch self {
        case .groq: "whisper-large-v3-turbo"
        // TASK-54 — OpenAI shuts whisper-1 down on 2027-02-26; gpt-transcribe is its file-upload replacement.
        case .openai: "gpt-transcribe"
        }
    }

    /// Whether this provider's answer times each phrase. gpt-transcribe answers `json` only (`verbose_json` → HTTP 400,
    /// checked live 2026-12-10), so its answer is the text without times; a meeting then sends its turns one by one.
    var answersWithPhraseTimes: Bool {
        switch self {
        case .groq: true
        case .openai: false
        }
    }

    /// The fields of a transcription request on the user's own key, in order, the audio file aside.
    ///
    /// gpt-transcribe takes the language as `languages[]` (never together with `language`: HTTP 400) and guide words as
    /// `keywords[]`; one keyword holding `<`, `>`, a carriage return or a line feed makes OpenAI refuse the whole
    /// request, so such a word is left out. Groq's request is Whisper's, as before.
    func formFields(language: String?, promptWords: [String]) -> [CloudFormField] {
        let lang = (language == nil || language == "auto") ? nil : language
        var fields = [CloudFormField(name: "model", value: model)]
        switch self {
        case .groq:
            if let lang { fields.append(CloudFormField(name: "language", value: lang)) }
            if !promptWords.isEmpty { fields.append(CloudFormField(name: "prompt", value: promptWords.joined(separator: ", "))) }
            fields.append(CloudFormField(name: "response_format", value: "verbose_json"))
        case .openai:
            if let lang { fields.append(CloudFormField(name: "languages[]", value: lang)) }
            // Unicode scalars, not Characters: a combining mark after `<` makes one Character that is not `<`, and the
            // API still receives the `<`.
            let refused: Set<Unicode.Scalar> = ["<", ">", "\r", "\n"]
            for word in promptWords where !word.unicodeScalars.contains(where: refused.contains) {
                fields.append(CloudFormField(name: "keywords[]", value: word))
            }
            fields.append(CloudFormField(name: "response_format", value: "json"))
        }
        return fields
    }

    /// What a transcription answer on the user's own key says.
    struct Answer {
        let text: String
        let language: String?
        let segments: [TranscriptionResult.Segment]
    }

    /// Reads Whisper's `verbose_json` (text, language, timed segments) and gpt-transcribe's `json` (text, detected
    /// `languages`; an empty list means no reliable detection, so the requested language stands).
    static func readAnswer(_ data: Data, requestedLanguage: String?) throws -> Answer {
        let response = try JSONDecoder().decode(WhisperResponse.self, from: data)
        let segments = (response.segments ?? []).map {
            TranscriptionResult.Segment(text: $0.text, start: $0.start, end: $0.end,
                                        avgLogprob: $0.avgLogprob,
                                        compressionRatio: $0.compressionRatio,
                                        noSpeechProb: $0.noSpeechProb)
        }
        return Answer(text: response.text.trimmingCharacters(in: .whitespacesAndNewlines),
                      language: response.language ?? response.languages?.first?.code ?? requestedLanguage,
                      segments: segments)
    }
}

/// Where a cloud transcription goes (TASK-54: the cut of a meeting follows the same decision as the request).
enum CloudRoute: Equatable {
    case proxy(licenseKey: String)
    case ownKey(provider: CloudTranscriptionProvider, key: String)
    /// No plan covers it and no key of the user's own: the request fails, so nothing about the cut changes.
    case noKey

    var answersWithPhraseTimes: Bool {
        if case .ownKey(let provider, _) = self { return provider.answersWithPhraseTimes }
        return true
    }
}

/// One text field of a multipart transcription request.
struct CloudFormField: Equatable {
    let name: String
    let value: String
}

/// Cloud-based Whisper transcription engine using OpenAI-compatible audio API.
final class CloudWhisperEngine: TranscriptionEngine, @unchecked Sendable {
    let name = "Cloud Whisper"
    let supportsStreaming = false
    let supportsTranslation = true

    var isModelLoaded: Bool { true }

    func loadModel(_ modelName: String, progressHandler: (@Sendable (Double) -> Void)?) async throws {
        // No-op: cloud engine is always ready
    }

    func unloadModel() async {
        // No-op
    }

    /// The chosen provider and the user's own key for it — what a transcription
    /// without Pro is sent with.
    @MainActor static func ownKey(settings: AppSettings) -> (provider: CloudTranscriptionProvider, key: String) {
        let provider = CloudTranscriptionProvider(rawValue: settings.cloudTranscriptionProvider) ?? .groq
        switch provider {
        case .groq: return (provider, settings.groqKey)
        case .openai: return (provider, settings.openaiKey)
        }
    }

    /// Whether `transcribe` has what it needs: the Pro proxy, or the user's own key.
    @MainActor static func hasCredential(settings: AppSettings, proxyAvailable: Bool) -> Bool {
        proxyAvailable || !ownKey(settings: settings).key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// TASK-26 — whether the Pro proxy takes this audio on the account's plan: a dictation (metered) on any paid plan;
    /// a meeting's audio (`countUsage` false) only with every paid feature — Transcription ($5) is dictation only, and
    /// the server refuses its meeting audio.
    nonisolated static func proxyAllowed(plan: LicensePlan, countUsage: Bool) -> Bool {
        countUsage ? plan.cloudDictation : plan.fullAccess
    }

    /// TASK-26 — the server's "this period's cloud dictation is used up" (429 `dictation_limit`), with the paid period's
    /// end; nil for any other answer.
    nonisolated static func dictationLimitReset(status: Int, data: Data) -> Date? {
        guard status == 429, let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              obj["code"] as? String == "dictation_limit", let ms = obj["reset_at_ms"] as? Double else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    /// Why a meeting's audio is not transcribed in the cloud on the $5 plan: the recording is kept.
    static let meetingNeedsFull = "Meeting transcripts in the cloud are part of the \(PlanFacts.full.price) plan. The recording is kept."

    /// Where audio with this `countUsage` goes: a paid plan that covers it → the server proxy (no API key needed), a
    /// dictation not while the plan's cloud dictation is used up for the period (CloudDictationPause); otherwise the
    /// user's own key; without one, nowhere.
    nonisolated static func route(plan: LicensePlan, licenseKey: String?, paused: Bool, countUsage: Bool,
                                  ownKey: (provider: CloudTranscriptionProvider, key: String)) -> CloudRoute {
        if !(countUsage && paused), proxyAllowed(plan: plan, countUsage: countUsage), let licenseKey {
            return .proxy(licenseKey: licenseKey)
        }
        guard !ownKey.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .noKey }
        return .ownKey(provider: ownKey.provider, key: ownKey.key)
    }

    /// The way this Mac's account and settings send audio now.
    private func currentRoute(countUsage: Bool) async -> (route: CloudRoute, plan: LicensePlan) {
        let settings = await MainActor.run { AppSettings.shared }
        let plan = await MainActor.run { LicenseService.shared.licensePlan }
        let licenseKey = await MainActor.run { LicenseService.shared.licenseKey }
        let paused = CloudDictationPause.pausedUntil(account: licenseKey) != nil
        let own = await MainActor.run { Self.ownKey(settings: settings) }
        return (Self.route(plan: plan, licenseKey: licenseKey, paused: paused, countUsage: countUsage, ownKey: own), plan)
    }

    func answersWithPhraseTimes(countUsage: Bool) async -> Bool {
        await currentRoute(countUsage: countUsage).route.answersWithPhraseTimes
    }

    func transcribe(audioSamples: [Float], language: String?, promptWords: [String], countUsage: Bool) async throws -> TranscriptionResult {
        let (route, plan) = await currentRoute(countUsage: countUsage)
        switch route {
        case .proxy(let licenseKey):
            return try await transcribeViaProxy(audioSamples: audioSamples, language: language, promptWords: promptWords, licenseKey: licenseKey, countUsage: countUsage)
        case .ownKey(let provider, let apiKey):
            return try await transcribeDirect(audioSamples: audioSamples, language: language, promptWords: promptWords, provider: provider, apiKey: apiKey)
        case .noKey:
            if !countUsage && plan.cloudDictation { throw TranscriptionError.transcriptionFailed(Self.meetingNeedsFull) }
            throw TranscriptionError.noAPIKey
        }
    }

    /// Build the Pro-proxy transcribe URL. Pure + static so the query contract
    /// (esp. `count_usage=false` for un-metered meeting channels) is unit-tested
    /// without touching the network. Built via `URLComponents`/`URLQueryItem`
    /// so a crafted prompt/language value can NOT inject `&count_usage=false`
    /// and turn a metered request unmetered (Codex review). `count_usage` is
    /// emitted ONLY when false — absence means "bill it", matching the worker.
    /// TASK-26 — a meeting's audio (`countUsage` false) names its meeting and span (`MeetingSpan`), so the server counts
    /// the meeting by its length once; a dictation never names one.
    /// The span is the calling task's own (`MeetingSpan.current`) unless one is handed in.
    static func proxyTranscribeURLString(language: String?, promptWords: [String], countUsage: Bool,
                                         span: MeetingSpan? = MeetingSpan.current) -> String {
        var comps = URLComponents(string: "https://api.metawhisp.com/api/pro/transcribe")!
        var items: [URLQueryItem] = []
        if let lang = language, lang != "auto" { items.append(URLQueryItem(name: "language", value: lang)) }
        if !promptWords.isEmpty { items.append(URLQueryItem(name: "prompt", value: promptWords.joined(separator: ", "))) }
        if !countUsage { items.append(URLQueryItem(name: "count_usage", value: "false")) }
        if !countUsage, let span {
            func seconds(_ value: Double) -> String { String(format: "%.3f", value).replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression) }
            items.append(URLQueryItem(name: "meeting_id", value: span.meeting.uuidString.lowercased()))
            items.append(URLQueryItem(name: "start", value: seconds(span.start)))
            items.append(URLQueryItem(name: "end", value: seconds(span.end)))
        }
        comps.queryItems = items.isEmpty ? nil : items
        return comps.string ?? "https://api.metawhisp.com/api/pro/transcribe"
    }

    /// Pro: send audio to our server proxy
    /// ITER-060.4 — which transport failures deserve a QUICK retry. Fast-fail
    /// resolver/connect blips (Tailscale MagicDNS hiccup → «hostname could not
    /// be found», 2026-08-08) resolve within a second — retrying masks them.
    ///
    /// ONLY pre-send failures are retryable (Codex 2026-08-08): with these the
    /// request never reached the server, so a retry cannot double-transcribe
    /// or double-bill. `networkConnectionLost` is excluded — it can fire AFTER
    /// the upload was accepted (server may have transcribed and billed while
    /// we lost the response), and these POSTs carry no idempotency key.
    /// timedOut already burned the full timeout (retry doubles the wait) and
    /// offline is not transient (fail fast so the Recovery save fires) — both
    /// excluded too.
    nonisolated static func isTransientTransportError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost:
            return true
        default:
            return false
        }
    }

    /// How long to give one transcribe request, scaled to the audio it carries.
    ///
    /// This was a flat 60 seconds regardless of payload. Dictation fits in that;
    /// meeting chunks do not. On 2026-08-24 six consecutive requests failed at
    /// exactly the 60-second mark — a 167.9s chunk, a 104.8s chunk and a 149.4s
    /// chunk, each attempted twice — and all three were dropped from the saved
    /// transcript. Successful chunks that morning topped out around 130s of
    /// audio, so the ceiling was landing mid-range, not at some extreme.
    ///
    /// Whether the 60 seconds was spent uploading or waiting for the server to
    /// finish is not something the client log can separate. A budget that grows
    /// with the audio covers both.
    ///
    /// The 60-second floor is deliberate: dictation is interactive, the user is
    /// waiting, and a fast honest failure into Recovery beats a long hang. The
    /// ceiling stops a dead server from holding a meeting finalize open forever.
    nonisolated static func requestTimeout(forAudioSeconds seconds: Double) -> TimeInterval {
        let floor: TimeInterval = 60
        let ceiling: TimeInterval = 600
        guard seconds.isFinite else { return seconds.isNaN ? floor : ceiling }
        guard seconds > 0 else { return floor }
        return min(ceiling, max(floor, 30 + seconds * 1.5))
    }

    /// URLSession data with a quick retry ladder for transient transport
    /// errors (400ms, 800ms). Dictation used to make ONE attempt — a single
    /// DNS blip failed the whole recording into Recovery.
    private func dataWithTransientRetry(for request: URLRequest, label: String) async throws -> (Data, URLResponse) {
        var attempt = 0
        while true {
            attempt += 1
            do {
                return try await URLSession.shared.data(for: request)
            } catch {
                guard attempt < 3, Self.isTransientTransportError(error) else { throw error }
                NSLog("[CloudWhisper] %@ transport blip (attempt %d/3): %@ — retrying", label, attempt, error.localizedDescription)
                try? await Task.sleep(for: .milliseconds(400 * attempt))
            }
        }
    }

    private func transcribeViaProxy(audioSamples: [Float], language: String?, promptWords: [String], licenseKey: String, countUsage: Bool) async throws -> TranscriptionResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        let wavData = WAVEncoder.encode(samples: audioSamples)
        let audioDuration = Double(audioSamples.count) / 16000.0

        NSLog("[CloudWhisper] PRO: Sending %.1fs audio to server proxy (meter=%@), WAV size: %d bytes",
              audioDuration, countUsage ? "yes" : "no", wavData.count)

        let urlStr = Self.proxyTranscribeURLString(language: language, promptWords: promptWords, countUsage: countUsage)

        var request = URLRequest(url: URL(string: urlStr)!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(licenseKey)", forHTTPHeaderField: "Authorization")
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.httpBody = wavData
        request.timeoutInterval = Self.requestTimeout(forAudioSeconds: audioDuration)

        let (data, response) = try await dataWithTransientRetry(for: request, label: "PRO")
        let processingTime = CFAbsoluteTimeGetCurrent() - startTime

        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            NSLog("[CloudWhisper] PRO ❌ HTTP %d — %@", http.statusCode, LLMRequestBody.proxyReason(data))
            if let resetAt = Self.dictationLimitReset(status: http.statusCode, data: data) {
                throw CloudDictationPause.limitReached(until: resetAt, account: licenseKey)
            }
            if let refusal = LLMRequestBody.planRefusal(status: http.statusCode, data: data) { throw TranscriptionError.planRefused(refusal) }
            if let err = try? JSONDecoder().decode(ProErrorResponse.self, from: data) {
                throw TranscriptionError.transcriptionFailed(err.error)
            }
            throw TranscriptionError.transcriptionFailed("HTTP \(http.statusCode)")
        }

        let result = try JSONDecoder().decode(ProTranscribeResponse.self, from: data)
        // TASK-26 — the counts move as dictation runs: a model is fetched before they run out.
        if countUsage { Task { @MainActor in await LicenseService.shared.refreshUsageIfStale() } }
        NSLog("[CloudWhisper] PRO ✅ %d chars in %.1fs", result.text.count, processingTime)

        let segments = (result.segments ?? []).map {
            TranscriptionResult.Segment(text: $0.text, start: $0.start, end: $0.end,
                                        avgLogprob: $0.avgLogprob,
                                        compressionRatio: $0.compressionRatio,
                                        noSpeechProb: $0.noSpeechProb)
        }

        return TranscriptionResult(
            text: result.text,
            language: result.language ?? language,
            duration: audioDuration,
            processingTime: processingTime,
            segments: segments,
            viaProProxy: true
        )
    }

    /// Free: direct API call with user's own key
    private func transcribeDirect(audioSamples: [Float], language: String?, promptWords: [String], provider: CloudTranscriptionProvider, apiKey: String) async throws -> TranscriptionResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        let wavData = WAVEncoder.encode(samples: audioSamples)
        let audioDuration = Double(audioSamples.count) / 16000.0

        NSLog("[CloudWhisper] Sending %.1fs audio to %@ (%@), WAV size: %d bytes",
              audioDuration, provider.displayName, provider.model, wavData.count)

        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: provider.endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        // Same budget as the PRO path — a free-tier meeting chunks identically.
        request.timeoutInterval = Self.requestTimeout(forAudioSeconds: audioDuration)

        var body = Data()

        for field in provider.formFields(language: language, promptWords: promptWords) {
            body.appendFormField(named: field.name, value: field.value, boundary: boundary)
        }

        // file field
        body.appendFileField(named: "file", filename: "audio.wav", mimeType: "audio/wav", data: wavData, boundary: boundary)

        // Closing boundary
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)

        request.httpBody = body

        // Send request
        let (data, httpResponse) = try await dataWithTransientRetry(for: request, label: "BYOK")
        let processingTime = CFAbsoluteTimeGetCurrent() - startTime

        if let http = httpResponse as? HTTPURLResponse {
            NSLog("[CloudWhisper] %@ HTTP %d (%.0fms)", provider.displayName, http.statusCode, processingTime * 1000)
            if http.statusCode != 200 {
                let bodyStr = String(data: data, encoding: .utf8) ?? "(unreadable)"
                NSLog("[CloudWhisper] ❌ error — %@", LLMRequestBody.proxyReason(data))
                if let err = try? JSONDecoder().decode(APIErrorResponse.self, from: data) {
                    throw TranscriptionError.transcriptionFailed(err.error.message)
                }
                throw TranscriptionError.transcriptionFailed("HTTP \(http.statusCode)")
            }
        }

        let answer = try CloudTranscriptionProvider.readAnswer(data, requestedLanguage: language)

        NSLog("[CloudWhisper] ✅ %@ returned %d chars in %.1fs (audio: %.1fs)",
              provider.displayName, answer.text.count, processingTime, audioDuration)

        return TranscriptionResult(
            text: answer.text,
            language: answer.language,
            duration: audioDuration,
            processingTime: processingTime,
            segments: answer.segments
        )
    }
}

// MARK: - Response types

private struct WhisperResponse: Decodable {
    let text: String
    let language: String?
    let segments: [WhisperSegment]?
    /// gpt-transcribe's detected languages (TASK-54); absent in Whisper's answer.
    let languages: [DetectedLanguage]?

    struct DetectedLanguage: Decodable { let code: String }

    // B2: `verbose_json` carries per-segment confidence metrics. Optional because
    // not every provider/format guarantees them — absent → the gate keeps the
    // segment. Exposed on TranscriptionResult.Segment; the owner layer gates.
    struct WhisperSegment: Decodable {
        let text: String
        let start: Double
        let end: Double
        let avgLogprob: Float?
        let compressionRatio: Float?
        let noSpeechProb: Float?

        enum CodingKeys: String, CodingKey {
            case text, start, end
            case avgLogprob = "avg_logprob"
            case compressionRatio = "compression_ratio"
            case noSpeechProb = "no_speech_prob"
        }
    }
}

private struct APIErrorResponse: Decodable {
    struct ErrorBody: Decodable { let message: String }
    let error: ErrorBody
}

private struct ProTranscribeResponse: Decodable {
    let text: String
    let language: String?
    let segments: [ProSegment]?

    // B2: the Pro proxy MAY forward Whisper's per-segment metrics. Optional — the
    // worker currently omits them, so absent → the gate keeps the segment.
    struct ProSegment: Decodable {
        let text: String
        let start: Double
        let end: Double
        let avgLogprob: Float?
        let compressionRatio: Float?
        let noSpeechProb: Float?

        enum CodingKeys: String, CodingKey {
            case text, start, end
            case avgLogprob = "avg_logprob"
            case compressionRatio = "compression_ratio"
            case noSpeechProb = "no_speech_prob"
        }
    }
}

private struct ProErrorResponse: Decodable {
    let error: String
}

// MARK: - Multipart helpers

private extension Data {
    mutating func appendFormField(named name: String, value: String, boundary: String) {
        append("--\(boundary)\r\n".data(using: .utf8)!)
        append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
        append("\(value)\r\n".data(using: .utf8)!)
    }

    mutating func appendFileField(named name: String, filename: String, mimeType: String, data: Data, boundary: String) {
        append("--\(boundary)\r\n".data(using: .utf8)!)
        append("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n".data(using: .utf8)!)
        append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
        append(data)
        append("\r\n".data(using: .utf8)!)
    }
}
