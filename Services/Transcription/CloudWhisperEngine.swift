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
    // TASK-74 step 4: the route, clock and transport can be replaced without network or credentials.
    struct System: Sendable {
        var route: @Sendable (Bool) async -> CloudRoute = { await CloudWhisperEngine.currentRoute(countUsage: $0).route }
        var now: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        /// The whole wait for the warm's answer (`timeoutInterval` only bounds a silence between bytes).
        var deadline: Duration = .seconds(2)
        var send: @Sendable (URLRequest, URLSession) async throws -> (Data, URLResponse) = {
            try await $1.data(for: $0)
        }
        /// The dictation's own connection: the warm opens it, a dictation's first try rides it (DictationConnection).
        var connection: DictationConnection = .shared
        /// TASK-26 — after a metered dictation's text: the counts move as dictation runs.
        var refreshUsage: @Sendable () -> Void = { Task { @MainActor in await LicenseService.shared.refreshUsageIfStale() } }
    }

    // TASK-74 step 4: one cooldown per account, shared by the app's engine instances.
    actor WarmThrottle {
        static let shared = WarmThrottle()
        private var attempts: [String: TimeInterval] = [:]

        func reserve(licenseKey: String, now: TimeInterval) -> Bool {
            attempts = attempts.filter { now - $0.value < 30 }
            guard attempts[licenseKey] == nil else { return false }
            attempts[licenseKey] = now
            return true
        }
    }

    private let system: System
    private let warmThrottle: WarmThrottle

    init(system: System = System(), warmThrottle: WarmThrottle = .shared) {
        self.system = system
        self.warmThrottle = warmThrottle
    }

    // TASK-74 step 4: advisory work never holds up the caller or reports a recording error.
    @discardableResult
    func warmForDictation() -> Task<Void, Never> {
        Task.detached { [system, warmThrottle] in
            guard case .proxy(let licenseKey) = await system.route(true),
                  await warmThrottle.reserve(licenseKey: licenseKey, now: system.now()) else { return }
            var request = URLRequest(url: URL(string: "https://api.metawhisp.com/api/pro/warm")!)
            request.httpMethod = "POST"
            request.setValue("Bearer \(licenseKey)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 2
            let started = system.now()
            // The connection the dictation's first try will ride, not the one every other feature shares.
            let sending = Task { try await system.connection.with { try await system.send(request, $0) } }
            let deadline = Task {
                try? await Task.sleep(for: system.deadline)
                sending.cancel()
            }
            let answer = try? await sending.value
            deadline.cancel()
            let status = (answer?.1 as? HTTPURLResponse).map { String($0.statusCode) } ?? "none"
            NSLog("[CloudWhisper] warm status=%@ %.2fs", status, system.now() - started)
        }
    }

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
    private static func currentRoute(countUsage: Bool) async -> (route: CloudRoute, plan: LicensePlan) {
        let settings = await MainActor.run { AppSettings.shared }
        let plan = await MainActor.run { LicenseService.shared.licensePlan }
        let licenseKey = await MainActor.run { LicenseService.shared.licenseKey }
        let paused = CloudDictationPause.pausedUntil(account: licenseKey) != nil
        let own = await MainActor.run { Self.ownKey(settings: settings) }
        return (Self.route(plan: plan, licenseKey: licenseKey, paused: paused, countUsage: countUsage, ownKey: own), plan)
    }

    func answersWithPhraseTimes(countUsage: Bool) async -> Bool {
        await Self.currentRoute(countUsage: countUsage).route.answersWithPhraseTimes
    }

    func transcribe(audioSamples: [Float], language: String?, promptWords: [String], countUsage: Bool) async throws -> TranscriptionResult {
        let (route, plan) = await Self.currentRoute(countUsage: countUsage)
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

    /// TASK-74 — when each try of one request is sent, counted from the first one's start.
    ///
    /// On a lossy network one connection can stall for tens of seconds while a new one goes through at once:
    /// 2026-12-16 the same 277 KB upload to the server took 0.5 s, 12 s, then failed at 24 s, back to back, and the
    /// server answered a dictation that the app waited 19.1 s for in 1.5 s. Healthy dictations are answered in about
    /// a second (43.6 s of audio in 1.3 s), so a dictation with no answer after 3 s plus a tenth of its length is sent
    /// again on a new connection, then once more; three tries at most.
    ///
    /// A meeting's chunk is sent once: nobody is waiting on it, and its retries are the meeting's own.
    ///
    /// Known cost: the request carries no idempotency key yet, so every try that reaches the server is counted, each
    /// at least its plan's minimum (10 s; 6 s on legacy Pro), and asks Groq once more. That happens when an earlier
    /// try reached the server and is still being answered, or its answer was lost on the way back; a try stuck on its
    /// way up is cancelled before the server has its audio. The app cannot tell the two apart: URLSession reports the
    /// whole body sent within 0.1 s even for 1.4 MB (measured 2026-12-16). At most two extra counts per dictation.
    nonisolated static func hedgeDelays(forAudioSeconds seconds: Double, countUsage: Bool) -> [TimeInterval] {
        guard countUsage else { return [0] }
        let length = seconds.isFinite && seconds > 0 ? seconds : (seconds == .infinity ? 600 : 0)
        let step = min(3 + length * 0.1, 30)
        return [0, step, step * 2]
    }

    /// Errors after which no other try can do better: the Mac is offline, or the dictation was cancelled.
    nonisolated static func endsEveryTry(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff, .cancelled: return true
        default: return false
        }
    }

    private enum HedgeEvent<T: Sendable>: Sendable {
        case answer(T, Int)
        case failed(Error, Int)
        case due(Int)
    }

    /// TASK-74 — sends try `i` at `delays[i]` and returns the first value `isAnswer` accepts; the tries still out are
    /// cancelled. A try that fails or is refused starts the next one at once, without waiting for its time. A refusal
    /// is the request's outcome only when every try sent was refused: one try's refusal can be caused by another,
    /// whichever reached the server first (the server holds a try's seconds against the quota until it is answered),
    /// so while any try can still bring text, a refusal waits. Every try refused means none held anything, and then
    /// the first try's refusal is returned as it was before repeats. Otherwise, when none answered, the first try's
    /// failure is thrown (the earliest try's, when the first was refused). Offline or a cancelled dictation ends them
    /// all at once (`endsEveryTry`). The tries are at most `delays.count`.
    nonisolated static func firstAnswer<T: Sendable>(delays: [TimeInterval],
                                                     isAnswer: @escaping @Sendable (T) -> Bool = { _ in true },
                                                     send: @escaping @Sendable (Int) async throws -> T) async throws -> (value: T, attempt: Int) {
        precondition(!delays.isEmpty, "a request is sent at least once")
        let clock = ContinuousClock()
        let start = clock.now
        return try await withThrowingTaskGroup(of: HedgeEvent<T>.self) { group in
            var launched = 0, running = 0
            var refusals: [Int: T] = [:], failures: [Int: Error] = [:]
            func launch() {
                let i = launched
                launched += 1
                running += 1
                group.addTask {
                    do { return .answer(try await send(i), i) } catch { return .failed(error, i) }
                }
                if launched < delays.count {
                    let next = launched
                    group.addTask {
                        try? await Task.sleep(until: start + .milliseconds(Int(delays[next] * 1000)), clock: clock)
                        return .due(next)
                    }
                }
            }
            /// A try ended without an answer: the next one goes now; with none left and none running, the request ends.
            func noAnswer() throws -> (value: T, attempt: Int)? {
                if launched < delays.count { launch(); return nil }
                guard running == 0 else { return nil }
                group.cancelAll()
                if failures.isEmpty, let refused = refusals[0] { return (refused, 0) }
                throw failures.min(by: { $0.key < $1.key })?.value ?? CancellationError()
            }
            launch()
            while let event = try await group.next() {
                switch event {
                case .answer(let value, let i):
                    running -= 1
                    if isAnswer(value) { group.cancelAll(); return (value, i) }
                    NSLog("[CloudWhisper] try %d of %d was refused — waiting for the others", i + 1, delays.count)
                    refusals[i] = value
                    if let ended = try noAnswer() { return ended }
                case .due(let i):
                    if launched == i && !Task.isCancelled { launch() }
                case .failed(let error, let i):
                    running -= 1
                    failures[i] = error
                    if endsEveryTry(error) { group.cancelAll(); throw error }
                    if let ended = try noAnswer() { return ended }
                }
            }
            throw failures.min(by: { $0.key < $1.key })?.value ?? CancellationError()
        }
    }

    /// TASK-74 — one try's answer from the server as `firstAnswer` weighs it. Text (200) and the quota refusal come
    /// back as they are: the quota refusal can be caused by another try of the same dictation holding the seconds, so
    /// it is the outcome only when every try got it. Any other refusal is thrown as this try's failure, the same error
    /// the dictation got before repeats; a failure beside a quota refusal means that refusal may have been caused by
    /// the failed try (the server held its seconds until Groq failed), so the dictation ends as the failure.
    nonisolated static func textOrQuotaRefusal(_ answer: (Data, URLResponse)) throws -> (Data, URLResponse) {
        guard let http = answer.1 as? HTTPURLResponse, http.statusCode != 200,
              dictationLimitReset(status: http.statusCode, data: answer.0) == nil else { return answer }
        NSLog("[CloudWhisper] PRO ❌ HTTP %d — %@", http.statusCode, LLMRequestBody.proxyReason(answer.0))
        throw proxyFailure(status: http.statusCode, data: answer.0)
    }

    /// What a refusal from the server proxy means to the app, other than the quota refusal (CloudDictationPause).
    nonisolated static func proxyFailure(status: Int, data: Data) -> Error {
        if let refusal = LLMRequestBody.planRefusal(status: status, data: data) { return TranscriptionError.planRefused(refusal) }
        if let err = try? JSONDecoder().decode(ProErrorResponse.self, from: data) { return TranscriptionError.transcriptionFailed(err.error) }
        return TranscriptionError.transcriptionFailed("HTTP \(status)")
    }

    /// URLSession data with a quick retry ladder for transient transport
    /// errors (400ms, 800ms). Dictation used to make ONE attempt — a single
    /// DNS blip failed the whole recording into Recovery.
    private func dataWithTransientRetry(for request: URLRequest, label: String) async throws -> (Data, URLResponse) {
        try await Self.dataWithTransientRetry(for: request, label: label, session: .shared)
    }

    /// `timedTry`: the dictation try this send belongs to; its sends then each write a `[Timing]` line (TASK-74 step 0).
    private static func dataWithTransientRetry(for request: URLRequest, label: String, session: URLSession,
                                               timedTry: Int? = nil) async throws -> (Data, URLResponse) {
        var attempt = 0
        while true {
            attempt += 1
            do {
                if let timedTry {
                    return try await RequestTiming.data(for: request, session: session, route: "transcribe",
                                                        attempt: "\(timedTry + 1).\(attempt)")
                }
                return try await session.data(for: request)
            } catch {
                guard attempt < 3, Self.isTransientTransportError(error) else { throw error }
                NSLog("[CloudWhisper] %@ transport blip (attempt %d/3): %@ — retrying", label, attempt, error.localizedDescription)
                try? await Task.sleep(for: .milliseconds(400 * attempt))
            }
        }
    }

    /// Internal, not private, so tests can drive a proxy dictation end to end with a stubbed connection.
    func transcribeViaProxy(audioSamples: [Float], language: String?, promptWords: [String], licenseKey: String, countUsage: Bool) async throws -> TranscriptionResult {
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

        // TASK-74 — a dictation with no answer in time is sent again on a new connection; the first answer wins.
        // A dictation's first try rides the dictation's own connection; the connection that brings its text carries
        // its cleanup and the next dictation (DictationConnection). A dictation is any recording the coordinator
        // transcribes inside a DictationTrace (a MetaChat voice question too); meetings keep the shared connection.
        let delays = Self.hedgeDelays(forAudioSeconds: audioDuration, countUsage: countUsage)
        let connection: DictationConnection? = DictationTrace.current == nil ? nil : system.connection
        let lease = connection?.borrow()
        defer { if let lease { connection?.release(lease) } }
        let hedges = connection?.hedges() ?? HedgeConnections()
        let sendRequest = request
        let ((data, response), attempt): ((Data, URLResponse), Int)
        do {
            ((data, response), attempt) = try await Self.firstAnswer(
                delays: delays, isAnswer: { (_, response) in (response as? HTTPURLResponse)?.statusCode == 200 }
            ) { i in
                let answer: (Data, URLResponse)
                if i == 0 {
                    answer = try await Self.dataWithTransientRetry(for: sendRequest, label: "PRO",
                                                                   session: lease?.session ?? .shared, timedTry: i)
                } else {
                    NSLog("[CloudWhisper] PRO no answer after %.1fs — try %d of %d on a new connection",
                          CFAbsoluteTimeGetCurrent() - startTime, i + 1, delays.count)
                    let session = hedges.open(for: i) { connection?.fresh() ?? URLSession(configuration: .ephemeral) }
                    answer = try await Self.dataWithTransientRetry(for: sendRequest, label: "PRO", session: session, timedTry: i)
                }
                return try Self.textOrQuotaRefusal(answer)
            }
        } catch {
            hedges.settle(winner: nil, connection: connection, lease: lease)
            throw error
        }
        // Only text moves the dictation to the connection that brought it; a refusal every try got delivers nothing.
        let delivered = (response as? HTTPURLResponse)?.statusCode == 200
        hedges.settle(winner: delivered ? attempt : nil, connection: connection, lease: lease)
        if delivered, attempt > 0, connection != nil {
            NSLog("[CloudWhisper] PRO try %d's connection now carries the dictation", attempt + 1)
        }
        let processingTime = CFAbsoluteTimeGetCurrent() - startTime
        DictationTrace.write(RequestTiming.winnerLine(route: "transcribe", attempt: attempt, response: response))
        if attempt > 0 { NSLog("[CloudWhisper] PRO answered by try %d of %d", attempt + 1, delays.count) }

        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            NSLog("[CloudWhisper] PRO ❌ HTTP %d — %@", http.statusCode, LLMRequestBody.proxyReason(data))
            if let resetAt = Self.dictationLimitReset(status: http.statusCode, data: data) {
                throw CloudDictationPause.limitReached(until: resetAt, account: licenseKey)
            }
            throw Self.proxyFailure(status: http.statusCode, data: data)
        }

        let result = try JSONDecoder().decode(ProTranscribeResponse.self, from: data)
        // TASK-26 — the counts move as dictation runs: a model is fetched before they run out.
        if countUsage { system.refreshUsage() }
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
