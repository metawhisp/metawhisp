import AVFoundation
import Foundation
import SoundAnalysis

/// What of a recording is speech — and so what may reach the recognizer (TASK-7).
///
/// Whisper writes text for any audio, speech or not. Over a press with nothing
/// said, over the quiet tail of a key held after the last word, over a long
/// pause, it writes the filler it learned for audio without a voice: in one
/// language a "to be continued" outro, in another "music", or the words of its
/// prompt. Lists of those fillers chase one at a time and never end. So the
/// recognizer is given speech only: a recording without speech is not sent at
/// all, and the silence before the first speech, after the last and in pauses
/// longer than `longestPause` is cut away — the same shape as dictation tools
/// that run a voice-activity detector before Whisper.
///
/// The detector is macOS's own sound classifier and its "speech" label: it
/// judges the sound, not the words, so it works for every language, and it
/// needs no model of ours. Measured on this Mac (2026-12-02): about 4 ms of
/// analysis per second of audio; speech scores 0.5–0.97 even when quiet, room
/// noise 0.00–0.01.
enum SpeechInRecording {
    /// One analysis window: its place in the recording, in seconds, and how sure
    /// the classifier is that it holds speech.
    struct Window: Equatable {
        let start: Double
        let end: Double
        let speech: Double
    }

    /// A window at or above this holds speech. Low on purpose: a real word lost
    /// costs more than a little silence sent.
    static let threshold = 0.3
    /// Speech windows at most this many seconds apart are one stretch, the pause between them kept; a longer pause
    /// is cut out.
    static let longestPause = 1.0
    static let windowSeconds = 1.0
    static let overlap = 0.5

    /// The recording without what holds no speech, or nil when nothing in it is
    /// speech. When the classifier cannot run, the recording goes whole, as it
    /// did before this check existed: a lost dictation is worse than a filler.
    static func speechOnly(_ samples: [Float], sampleRate: Double = 16_000) -> [Float]? {
        do {
            return keep(samples, windows: try windows(of: samples, sampleRate: sampleRate), sampleRate: sampleRate)
        } catch {
            NSLog("[Speech] ⚠️ the speech check could not run (%@) — the whole recording is sent",
                  error.localizedDescription)
            return samples
        }
    }

    /// The cutting rules, apart from the classifier. Windows may reach past the
    /// end of the recording; what is kept never does.
    static func keep(_ samples: [Float], windows: [Window], sampleRate: Double = 16_000) -> [Float]? {
        let speech = windows.filter { $0.speech >= threshold }.sorted { $0.start < $1.start }
        guard !speech.isEmpty else { return nil }

        // Stretches of speech: windows that overlap or stand at most `longestPause` apart are one stretch.
        var stretches: [(start: Double, end: Double)] = []
        for window in speech {
            if let last = stretches.last, window.start - last.end <= longestPause {
                stretches[stretches.count - 1].end = max(last.end, window.end)
            } else {
                stretches.append((window.start, window.end))
            }
        }

        // The pauses between stretches are cut out. A window scores speech only when a good part of it is speech, so
        // each stretch carries about half a second of silence at either edge: speech on both sides of a cut stays
        // apart by about a second, as it does when a voice-activity detector keeps a margin around each word.
        func index(_ seconds: Double) -> Int { min(samples.count, max(0, Int((seconds * sampleRate).rounded()))) }
        var kept: [Float] = []
        for stretch in stretches {
            let from = index(stretch.start), to = index(stretch.end)
            if from < to { kept += samples[from ..< to] }
        }
        return kept.isEmpty ? nil : kept
    }

    /// The classifier's speech score for every window of the recording. The
    /// analysis gets a window of silence appended, so the last stretch of the
    /// recording is judged in a full window too; a clip shorter than a window
    /// is judged that way as a whole.
    static func windows(of samples: [Float], sampleRate: Double = 16_000) throws -> [Window] {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: 1, interleaved: false) else { throw Failure.noFormat }
        let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        request.windowDuration = CMTime(seconds: windowSeconds, preferredTimescale: CMTimeScale(sampleRate))
        request.overlapFactor = overlap
        let analyzer = SNAudioStreamAnalyzer(format: format)
        let collector = Collector()
        try analyzer.add(request, withObserver: collector)

        let padded = samples + [Float](repeating: 0, count: Int(windowSeconds * sampleRate))
        let chunk = Int(sampleRate)
        var position = 0
        while position < padded.count {
            let count = min(chunk, padded.count - position)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let channel = buffer.floatChannelData?[0] else { throw Failure.noBuffer }
            buffer.frameLength = AVAudioFrameCount(count)
            padded.withUnsafeBufferPointer { source in
                channel.update(from: source.baseAddress! + position, count: count)
            }
            analyzer.analyze(buffer, atAudioFramePosition: AVAudioFramePosition(position))
            position += count
        }
        analyzer.completeAnalysis()
        if let failure = collector.failure { throw failure }
        return collector.windows
    }

    enum Failure: Error {
        case noFormat
        case noBuffer
    }

    /// Gathers the classifier's results; the analyzer may call it on its own queue.
    private final class Collector: NSObject, SNResultsObserving, @unchecked Sendable {
        private let lock = NSLock()
        private var gathered: [Window] = []
        private var error: Error?

        var windows: [Window] {
            lock.lock()
            defer { lock.unlock() }
            return gathered
        }

        var failure: Error? {
            lock.lock()
            defer { lock.unlock() }
            return error
        }

        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            let window = Window(start: result.timeRange.start.seconds,
                                end: CMTimeRangeGetEnd(result.timeRange).seconds,
                                speech: result.classification(forIdentifier: "speech")?.confidence ?? 0)
            lock.lock()
            gathered.append(window)
            lock.unlock()
        }

        func request(_ request: SNRequest, didFailWithError error: Error) {
            lock.lock()
            self.error = error
            lock.unlock()
        }
    }
}
