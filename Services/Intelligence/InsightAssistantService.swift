import Foundation
import SwiftData

/// Orchestrates the proactive insight pipeline (ITER-027 v1, text-only).
///
/// Flow per `evaluate(...)` call:
///   1. Build the user-prompt via `InsightPrompts.buildUserPrompt` (current
///      app + window + OCR + the bounded pack of the user's own records +
///      previous insights).
///   2. POST `system` + `user` to the Pro proxy at `/api/pro/advice` —
///      mirrors `AdviceService.callProProxy` (existing well-trodden path).
///   3. Parse the response via `InsightOutputParser.parse(jsonString:)`.
///   4. Drop anything below the confidence threshold (default 0.75 — tuned
///      down from reference 0.85 for v1; user can raise via Settings).
///   5. Drop duplicates via `InsightDedupChecker.isDuplicate(candidate:recent:)`.
///   6. Return the kept `ExtractedInsight` so the caller can surface it.
///
/// State held: in-memory `recentInsights` rolling window for dedup. The
/// caller (ProactiveContextService) seeds this from `InsightStorage` on
/// app launch (ITER-027.4) so dedup survives restart.
///
/// Karpathy: this v1 service is deliberately one concrete class, no
/// `ProactiveAssistant` protocol. We extract the protocol when assistant
/// #2 (Focus / Memory / Goals) ships — not before.
@MainActor
final class InsightAssistantService: ObservableObject {
    /// ITER-041 — proactive insight generation on medium tier
    /// (gpt-oss-20b).
    static let llmTier: LLMTier = .medium
    static let llmServiceId: String = "InsightAssistantService"

    // MARK: - Tunables

    /// Lowest confidence we accept for a `provide_advice` outcome. Below
    /// this we treat the LLM's own self-doubt as a signal to stay silent.
    /// 2026-08-08 — raised to the reference default 0.85 («high threshold —
    /// only show when very confident»). The v1 experiment at 0.75 let
    /// screen-echo junk through («Rerun Failed Agents» while the user is
    /// LOOKING at the failed-agents list — user: «бесполезные подсказки»);
    /// paired with the confidence RUBRIC in the prompt, 0.85 keeps only the
    /// mistake-prevention / genuinely non-obvious classes.
    var minConfidence: Double = 0.85

    /// Cap on the in-memory dedup window. Longer than the prompt's 30-cap
    /// so we keep dedup memory across multiple ticks even when the prompt
    /// only sees the most-recent slice.
    private let dedupWindow: Int = 50

    // MARK: - State

    /// Rolling window of recently-surfaced insights for dedup. Newest first.
    /// Seeded by caller from `InsightStorage` on launch.
    private(set) var recentInsights: [ExtractedInsight] = []

    /// `true` while a request is in flight. Caller (ProactiveContextService)
    /// already gates on its own `isRunning`; this is a second-line guard
    /// in case some other path calls us re-entrantly.
    private(set) var isEvaluating: Bool = false

    /// The one text request of a run. A property only so a test can stand in
    /// for the network; the app keeps this default.
    var adviceRequest: @MainActor (_ system: String, _ user: String, _ licenseKey: String) async throws -> String = { system, user, licenseKey in
        try await InsightAssistantService.callProProxy(system: system, user: user, licenseKey: licenseKey)
    }

    /// What the last `evaluate` cost and did. Read by the caller straight after
    /// the call and written to the run's metrics row.
    ///
    /// A single field rather than a return value because the interesting case
    /// is the one that returns nothing: a run that ends in `no_advice` produces
    /// no `Evaluation`, and it still cost a request.
    private(set) var tally = ScreenAgentRunMetrics.Tally()

    // MARK: - Public API

    /// Single evaluation tick. Returns the insight to surface, or `nil`
    /// when there's nothing worth showing (LLM said `no_advice`, parse
    /// failed, confidence below threshold, or duplicate).
    /// ITER-069 — what evaluate() found. The records it rested on are not
    /// returned: the caller built the pack and passes it to the director itself.
    struct Evaluation {
        let insight: ExtractedInsight
        /// Which rule sheet produced this; recording one identity for two
        /// routes made the journal's "which prompt edit changed the behaviour"
        /// query wrong (Codex).
        let promptVersion: String
    }

    func evaluate(
        appName: String,
        windowTitle: String?,
        ocr: String,
        licenseKey: String,
        context: InsightContextPack
    ) async -> Evaluation? {
        guard !isEvaluating else { return nil }
        isEvaluating = true
        defer { isEvaluating = false }
        // Reset per run. One evaluation at a time (the guard above), so a
        // single field is the whole bookkeeping — no queue, no identity to get
        // wrong.
        tally = ScreenAgentRunMetrics.Tally()
        let runStartedAt = Date()
        defer { tally.totalMilliseconds = Int(Date().timeIntervalSince(runStartedAt) * 1000) }

        let userPrompt = InsightPrompts.buildUserPrompt(
            appName: appName,
            windowTitle: windowTitle,
            ocr: ocr,
            previousInsights: recentInsights.map { $0.body },
            context: context
        )

        let raw: String
        do {
            // Counted before it is made: an attempt is paid for whether or
            // not it answers.
            tally.textModelCallCount += 1
            raw = try await adviceRequest(InsightPrompts.hintSystemPrompt, userPrompt, licenseKey)
        } catch {
            NSLog("[Insight] proxy error (graceful): %@", error.localizedDescription)
            return nil
        }

        switch InsightOutputParser.parse(jsonString: raw) {
        case let .provideInsight(insight):
            return acceptCandidate(insight).map {
                Evaluation(insight: $0, promptVersion: ScreenAgentPrompts.insightHint.version)
            }

        case let .noInsight(reason):
            NSLog("[Insight] no advice: %@", reason)
            return nil

        case .parseError:
            NSLog("[Insight] parse error (graceful) — body=%@",
                  String(raw.prefix(200)))
            return nil
        }
    }

    /// The acceptance gate of a run: confidence floor → dedup window →
    /// remember + return. This is where a repeat is stopped; internal so a
    /// test can hold it to that.
    func acceptCandidate(_ insight: ExtractedInsight) -> ExtractedInsight? {
        // Confidence floor — the LLM's own confidence acts as a soft gate.
        guard insight.confidence >= minConfidence else {
            NSLog("[Insight] dropped — confidence %.2f below floor %.2f: %@",
                  insight.confidence, minConfidence,
                  String(insight.body.prefix(80)))
            return nil
        }
        // Dedup against the rolling window. Survives restart because the
        // caller seeds `recentInsights` from `InsightStorage` at launch.
        if InsightDedupChecker.isDuplicate(candidate: insight, recent: recentInsights) {
            NSLog("[Insight] dropped — duplicate of recent: %@",
                  String(insight.body.prefix(80)))
            return nil
        }
        rememberLocally(insight)
        NSLog("[Insight] ✅ surfacing: %@ (conf=%.2f)",
              String(insight.body.prefix(100)), insight.confidence)
        return insight
    }

    /// Codex P0 — undo a session-dedup entry for an insight a downstream guard
    /// rejected. Remembering happened at return time, so without this a
    /// rejection also silenced every equivalent retry for the whole session.
    func retract(_ insight: ExtractedInsight) {
        recentInsights.removeAll { $0.body == insight.body }
    }

    /// Caller (ProactiveContextService) seeds the rolling dedup window at
    /// launch from `InsightStorage`. Trusted input — we replace whatever
    /// was there.
    func seedDedup(from history: [ExtractedInsight]) {
        recentInsights = Array(history.prefix(dedupWindow))
    }

    // MARK: - Internal

    /// Append `insight` to the front of `recentInsights`, evict overflow.
    private func rememberLocally(_ insight: ExtractedInsight) {
        recentInsights.insert(insight, at: 0)
        if recentInsights.count > dedupWindow {
            recentInsights.removeLast(recentInsights.count - dedupWindow)
        }
    }

    /// Pro proxy call. Mirrors `AdviceService.callProProxy`:
    /// POST `https://api.metawhisp.com/api/pro/advice` with JSON body
    /// `{ system, user }`, Bearer auth, 30s timeout, returns `{ text }`.
    /// The bytes of one advice request. Keys in a fixed order, so the same
    /// inputs always make the same request — a dictionary's own order changes
    /// from launch to launch.
    nonisolated static func adviceRequestBody(system: String, user: String) throws -> Data {
        let body = LLMRequestBody.proAdviceBody(
            system: system, user: user, tier: llmTier, serviceId: llmServiceId)
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    private static func callProProxy(
        system: String,
        user: String,
        licenseKey: String
    ) async throws -> String {
        let url = URL(string: "https://api.metawhisp.com/api/pro/advice")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(licenseKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30

        request.httpBody = try adviceRequestBody(system: system, user: user)

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            NSLog("[Insight] proxy ❌ HTTP %d — %@", http.statusCode, LLMRequestBody.proxyReason(data))
            throw NSError(
                domain: "InsightAssistantService",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "proxy HTTP \(http.statusCode)"]
            )
        }
        struct ProResponse: Decodable { let text: String }
        let decoded = try JSONDecoder().decode(ProResponse.self, from: data)
        return decoded.text
    }
}
