import AVFoundation
import Foundation
import SoundAnalysis

/// Whether a recording holds speech — and so whether it may reach the recognizer (TASK-7).
///
/// Whisper writes text for any audio, speech or not: over a press with nothing said it writes the filler it learned
/// for audio without a voice (in one language a "to be continued" outro, in another "music"). A recording in which no
/// window is speech is therefore not sent at all. A recording that holds speech goes whole. Cutting the silence before,
/// after and between its speech windows cut the owner's own words on his microphone (2026-12-03: a 17.8 s dictation
/// sent as 9.5 s ended mid-sentence, another sent 4 s of 12.4 s; words per second of his dictations fell from about
/// 1.75 to 1.1 from the day the cutting began), so nothing inside a spoken recording is cut.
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
    static let windowSeconds = 1.0
    static let overlap = 0.5

    /// The recording, whole, when any of it is speech; nil when none of it is. When the classifier cannot run, the
    /// recording goes whole, as it did before this check existed: a lost dictation is worse than a filler.
    ///
    /// TASK-74 step 2 — the recording is fed a second at a time, and the search stops at the first window that is speech:
    /// the recording then goes whole, so nothing about what is sent changes, only how much of it is listened to first.
    /// A dictation is spoken from its first seconds, so a 50 s one is judged after about 2 s of analysis instead of
    /// all 50. "No speech" is decided only after the whole recording, its padding and `completeAnalysis`: a word in
    /// the last second is still found.
    static func speechOnly(_ samples: [Float], sampleRate: Double = 16_000,
                           source makeSource: (Double) throws -> any SpeechWindowSource = { try Classifier(sampleRate: $0) }) -> [Float]? {
        guard !samples.isEmpty else { return nil }
        do {
            let source = try makeSource(sampleRate)
            let padded = samples + [Float](repeating: 0, count: Int(windowSeconds * sampleRate))
            let chunk = Int(sampleRate)
            var position = 0
            while position < padded.count {
                let count = min(chunk, padded.count - position)
                try padded.withUnsafeBufferPointer { try source.analyze(UnsafeBufferPointer(rebasing: $0[position..<position + count]), at: position) }
                position += count
                if let failure = source.failure { throw failure }
                if source.windows.contains(where: { $0.speech >= threshold }) { return samples }
            }
            source.complete()
            if let failure = source.failure { throw failure }
            return keep(samples, windows: source.windows, sampleRate: sampleRate)
        } catch {
            NSLog("[Speech] ⚠️ the speech check could not run (%@) — the whole recording is sent",
                  error.localizedDescription)
            return samples
        }
    }

    /// The rule, apart from the classifier: the whole recording when any window is speech, nil when none is.
    static func keep(_ samples: [Float], windows: [Window], sampleRate: Double = 16_000) -> [Float]? {
        guard !samples.isEmpty, windows.contains(where: { $0.speech >= threshold }) else { return nil }
        return samples
    }

    /// The classifier's speech score for every window of the recording. The
    /// analysis gets a window of silence appended, so the last stretch of the
    /// recording is judged in a full window too; a clip shorter than a window
    /// is judged that way as a whole.
    static func windows(of samples: [Float], sampleRate: Double = 16_000) throws -> [Window] {
        let source = try Classifier(sampleRate: sampleRate)
        let padded = samples + [Float](repeating: 0, count: Int(windowSeconds * sampleRate))
        let chunk = Int(sampleRate)
        var position = 0
        while position < padded.count {
            let count = min(chunk, padded.count - position)
            try padded.withUnsafeBufferPointer { try source.analyze(UnsafeBufferPointer(rebasing: $0[position..<position + count]), at: position) }
            position += count
        }
        source.complete()
        if let failure = source.failure { throw failure }
        return source.windows
    }

    /// Loads the classifier once, the way a recording's check would, on a second of silence: the first classifier
    /// made in a process costs 0.3–0.5 s of loading (measured 2026-12-17), which then no dictation waits for.
    static func warmUp(sampleRate: Double = 16_000) {
        do {
            _ = try windows(of: [Float](repeating: 0, count: Int(sampleRate)), sampleRate: sampleRate)
        } catch {
            NSLog("[Speech] ⚠️ the classifier warm-up failed (%@) — the first check loads it", error.localizedDescription)
        }
    }

    /// macOS's sound classifier as a window source: its "speech" score for each window, as the audio is fed.
    final class Classifier: SpeechWindowSource {
        private let format: AVAudioFormat
        private let analyzer: SNAudioStreamAnalyzer
        private let collector = Collector()

        init(sampleRate: Double) throws {
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                             channels: 1, interleaved: false) else { throw Failure.noFormat }
            let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
            request.windowDuration = CMTime(seconds: windowSeconds, preferredTimescale: CMTimeScale(sampleRate))
            request.overlapFactor = overlap
            self.format = format
            analyzer = SNAudioStreamAnalyzer(format: format)
            try analyzer.add(request, withObserver: collector)
        }

        func analyze(_ samples: UnsafeBufferPointer<Float>, at position: Int) throws {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
                  let channel = buffer.floatChannelData?[0], let base = samples.baseAddress else { throw Failure.noBuffer }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            channel.update(from: base, count: samples.count)
            analyzer.analyze(buffer, atAudioFramePosition: AVAudioFramePosition(position))
        }

        func complete() { analyzer.completeAnalysis() }
        var windows: [Window] { collector.windows }
        var failure: Error? { collector.failure }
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

/// Where a recording's speech scores come from (TASK-74 step 2): fed the recording a stretch at a time, it gives the windows
/// scored so far. macOS's classifier in the app; a scripted sequence in tests.
protocol SpeechWindowSource: AnyObject {
    /// Feeds the stretch of the recording that starts at sample `position`.
    func analyze(_ samples: UnsafeBufferPointer<Float>, at position: Int) throws
    /// Ends the recording: windows still open are scored.
    func complete()
    /// Every window scored so far.
    var windows: [SpeechInRecording.Window] { get }
    /// Why the scoring failed, once it has.
    var failure: Error? { get }
}

/// TASK-74 step 2 — the classifier's one load per process, shared by dictation and practice. It starts at the first
/// recording's check or a few seconds after launch, whichever comes first; a check waits only for a load already under
/// way, never for the launch timer.
actor SpeechWarmUp {
    static let shared = SpeechWarmUp()

    private let load: @Sendable () -> Void
    private var loading: Task<Void, Never>?

    init(load: @escaping @Sendable () -> Void = { SpeechInRecording.warmUp() }) {
        self.load = load
    }

    /// The load is done, started now if it had not started.
    func ready() async {
        await start(priority: .userInitiated).value
    }

    /// Starts the load if it has not started; the same load for every caller.
    @discardableResult
    func start(priority: TaskPriority = .utility) -> Task<Void, Never> {
        if let loading { return loading }
        let load = load
        let task = Task.detached(priority: priority) { load() }
        loading = task
        return task
    }

    /// The launch timer: the load starts after `delay`, unless a recording started it first.
    nonisolated func startAfterLaunch(delay: Duration = .seconds(5)) {
        Task.detached(priority: .utility) { [self] in
            try? await Task.sleep(for: delay)
            await self.start()
        }
    }
}
