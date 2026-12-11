import Foundation
import WhisperKit

/// WhisperKit-based transcription engine. Runs entirely on-device using Metal.
final class WhisperKitEngine: TranscriptionEngine, @unchecked Sendable {
    let name = "WhisperKit"
    let supportsStreaming = false
    let supportsTranslation = true

    private var whisperKit: WhisperKit?
    private let lock = NSLock()
    /// The install's model folder (F1). WhisperKit finds the model and its
    /// tokenizer under the base the download used; left to its default, a
    /// load looks in ~/Documents/huggingface and downloads there again.
    private let downloadBase: URL

    init(downloadBase: URL = ModelFolder.current.base) {
        self.downloadBase = downloadBase
    }

    /// The kit is kept only once its CoreML weights have loaded (`load: true`
    /// below), so holding one is the model's real state.
    var isModelLoaded: Bool {
        lock.withLock { whisperKit != nil }
    }

    /// `load: true` — step-1 review #8. WhisperKit loads the weights in its
    /// init only when asked, or when given a model folder; left alone it
    /// loaded them at the first transcription, so readiness and a best-model
    /// swap counted as done before the weights were ever read, and broken ones
    /// failed on the user's first dictation instead.
    static func config(variant: String, downloadBase: URL) -> WhisperKitConfig {
        WhisperKitConfig(
            model: variant,
            downloadBase: downloadBase,
            computeOptions: ModelComputeOptions(
                audioEncoderCompute: .cpuAndGPU,
                textDecoderCompute: .cpuAndGPU
            ),
            verbose: false,
            load: true
        )
    }

    /// Load a model by its variant name (e.g. "openai_whisper-large-v3_turbo").
    /// Returns once the weights are loaded. Not isolated to an actor, so the
    /// load runs off the main thread whoever awaits it.
    func loadModel(_ variant: String, progressHandler: (@Sendable (Double) -> Void)?) async throws {
        let kit = try await WhisperKit(Self.config(variant: variant, downloadBase: downloadBase))

        lock.withLock {
            self.whisperKit = kit
        }
    }

    func unloadModel() async {
        lock.withLock {
            self.whisperKit = nil
        }
    }

    // `countUsage` ignored — on-device WhisperKit never bills the Pro quota.
    // No default args (they'd collide with the protocol extension's 3-arg
    // convenience on concrete calls) — the extension supplies the short forms.
    func transcribe(audioSamples: [Float], language: String?, promptWords: [String], countUsage: Bool) async throws -> TranscriptionResult {
        guard let kit = lock.withLock({ whisperKit }) else {
            throw TranscriptionError.modelNotLoaded
        }

        let startTime = CFAbsoluteTimeGetCurrent()

        let lang = TranscriptionLanguageResolver.resolveLanguage(language)

        // Encode dictionary words as prompt tokens for better recognition
        var promptTokens: [Int]?
        if !promptWords.isEmpty, let tokenizer = kit.tokenizer {
            let promptText = promptWords.joined(separator: ", ")
            let tokens = tokenizer.encode(text: " " + promptText).filter {
                $0 < tokenizer.specialTokens.specialTokenBegin
            }
            if !tokens.isEmpty {
                promptTokens = tokens
                NSLog("[WhisperKit] 📖 Prompt: %d words → %d tokens (%@)", promptWords.count, tokens.count, String(promptText.prefix(80)))
            }
        }

        let decodingOptions = DecodingOptions(
            task: .transcribe,
            language: lang,
            temperature: 0,
            // TR-4: cap temperature fallback. The default (5) retries up to t=1.0 and
            // returns that last high-temp attempt unconditionally even when it still
            // fails the thresholds — the "fluent hallucination" source. Capped to 2
            // (not 1) so ONE productive retry can still rescue hard-but-real audio
            // (accent/noise) before the owner-layer confidence gate judges it.
            temperatureFallbackCount: 2,
            usePrefillPrompt: true,
            usePrefillCache: lang != nil,
            detectLanguage: TranscriptionLanguageResolver.whisperDetectLanguage(language: lang),
            skipSpecialTokens: true,
            wordTimestamps: false,
            promptTokens: promptTokens,
            noSpeechThreshold: 0.6,
            chunkingStrategy: .vad
        )

        let results = try await kit.transcribe(
            audioArray: audioSamples,
            decodeOptions: decodingOptions
        )

        let processingTime = CFAbsoluteTimeGetCurrent() - startTime
        let audioDuration = Double(audioSamples.count) / 16000.0

        // Combine all result segments, cleaning hallucinated tails
        let allTexts = results.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
        var cleaned: [String] = []
        for (i, t) in allTexts.enumerated() {
            let result = Self.cleanHallucinations(t)
            if result.isEmpty {
                NSLog("[WhisperKit]   [%d] ❌ dropped (hallucination): %d chars", i, t.count)
            } else if result != t {
                NSLog("[WhisperKit]   [%d] ✂️ trimmed tail (%d chars left)", i, result.count)
                cleaned.append(result)
            } else {
                cleaned.append(result)
            }
        }

        // Deduplicate consecutive repeated segments
        var deduped: [String] = []
        for segment in cleaned {
            let norm = segment.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if let last = deduped.last,
               last.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == norm {
                NSLog("[WhisperKit] ❌ dropped duplicate segment (%d chars)", segment.count)
                continue
            }
            deduped.append(segment)
        }

        if allTexts.count != deduped.count {
            NSLog("[WhisperKit] Segments: %d total, %d after hallucination+dedup filter", allTexts.count, deduped.count)
        }

        let text = deduped.joined(separator: " ")

        let segments = results.map { result in
            // WhisperKit assigns the SAME window-level metrics to every inner
            // segment of a VAD window, so the first is representative. Exposed here,
            // NOT acted on — the owner layers (dictation → clipboard recovery,
            // meeting → per-utterance drop) apply the confidence gate where speech
            // can be recovered, so the engine never blanks text.
            let m = result.segments.first
            return TranscriptionResult.Segment(
                text: result.text.trimmingCharacters(in: .whitespacesAndNewlines),
                start: TimeInterval(result.segments.first?.start ?? 0),
                end: TimeInterval(result.segments.last?.end ?? Float(audioDuration)),
                avgLogprob: m?.avgLogprob,
                compressionRatio: m?.compressionRatio,
                noSpeechProb: m?.noSpeechProb
            )
        }

        let detectedLanguage = results.first?.language

        return TranscriptionResult(
            text: text,
            language: detectedLanguage,
            duration: audioDuration,
            processingTime: processingTime,
            segments: segments
        )
    }

    // MARK: - Hallucination Filter

    /// Common Whisper hallucination patterns (repeated phrases, music cues, etc.)
    private static let hallucinationPatterns: [String] = [
        "продолжение следует", "подписывайтесь на канал", "ставьте лайк",
        "спасибо за просмотр", "спасибо за внимание", "до новых встреч",
        "субтитры", "субтитры сделал", "спасибо за субтитры",
        "редактор субтитров", "титры",
        "thanks for watching", "thank you for watching", "subscribe",
        "please like and subscribe", "subtitles by", "subtitles",
        "translated by", "subs by", "music", "♪",
    ]

    /// Clean hallucinations: if text IS a hallucination → return empty.
    /// If text ENDS with a hallucination phrase → trim it off, keep the real part.
    private static func cleanHallucinations(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.isEmpty { return "" }

        // Pure repeated characters (e.g. "ааааа", "........")
        let unique = Set(lower.filter { !$0.isWhitespace && !$0.isPunctuation })
        if unique.count <= 2 && lower.count > 3 { return "" }

        // Repeated phrase within segment (e.g. "Субтитры сделал X Субтитры сделал X")
        let words = trimmed.split(separator: " ")
        if words.count >= 6 {
            for len in stride(from: words.count / 2, through: 3, by: -1) {
                let chunk = words[0..<len].joined(separator: " ").lowercased()
                let rest = words[len...].joined(separator: " ").lowercased()
                if rest.hasPrefix(chunk) {
                    for p in hallucinationPatterns where chunk.contains(p) { return "" }
                    return words[0..<len].joined(separator: " ")
                }
            }
        }

        // If the ENTIRE text is a hallucination phrase → drop
        for pattern in hallucinationPatterns {
            if lower == pattern { return "" }
        }

        // If text ENDS with a hallucination phrase → trim the tail, keep the rest
        var result = trimmed
        for pattern in hallucinationPatterns {
            if let range = result.lowercased().range(of: pattern, options: .backwards) {
                // Only trim if the hallucination is in the last 30% of text
                let pos = result.distance(from: result.startIndex, to: range.lowerBound)
                if pos > result.count / 2 {
                    result = String(result[..<range.lowerBound])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        return result
    }

}

// Shared transcription errors (used by WhisperKitEngine + CloudWhisperEngine)
enum TranscriptionError: LocalizedError {
    case modelNotLoaded
    case noAPIKey
    case transcriptionFailed(String)
    /// TASK-26 — the plan's cloud dictation is used up until `resetAt`, the paid period's end.
    case cloudLimit(resetAt: Date)
    /// TASK-26 — the plan does not open this audio, or its limit is used up: the server's own words.
    case planRefused(String)

    var errorDescription: String? {
        switch self {
        case .modelNotLoaded: "No model loaded. Download a model first."
        case .noAPIKey: "No API key set — add one in Settings, or upgrade to Pro."
        case .transcriptionFailed(let msg): "Transcription failed: \(msg)"
        case .cloudLimit(let resetAt): TranscriptionCoordinator.cloudDictationPausedLine(until: resetAt)
        case .planRefused(let words): words
        }
    }
}
