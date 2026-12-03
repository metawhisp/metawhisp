import Foundation
import SwiftData
import XCTest
@testable import MetaWhisp

/// TASK-7 — a dictation reaches the recognizer as speech only.
///
/// The owner's dictations pasted a sentence he never said: alone after a press
/// with nothing said (63 times since August), or after his last words when he
/// held the key a while (33 times). Whisper writes a filler for audio without
/// speech; the stand-in engine below does the same, so these tests fail for as
/// long as anything but speech reaches it.
@MainActor
final class DictationSpeechOnlyTests: XCTestCase {
    private var savedEngine = ""
    private var savedAutoSubmit = true
    private var island = VoiceQuestionState()

    override func setUpWithError() throws {
        savedEngine = AppSettings.shared.transcriptionEngine
        savedAutoSubmit = AppSettings.shared.autoSubmit
        // The stand-in engine plays the cloud one; nothing is pasted anywhere.
        AppSettings.shared.transcriptionEngine = "cloud"
        AppSettings.shared.autoSubmit = false
        island = VoiceQuestionState()
    }

    override func tearDownWithError() throws {
        island.dismiss()
        AppSettings.shared.transcriptionEngine = savedEngine
        AppSettings.shared.autoSubmit = savedAutoSubmit
    }

    private func coordinator(_ microphone: FakeMicrophone, _ engine: any TranscriptionEngine) -> TranscriptionCoordinator {
        TranscriptionCoordinator(recorder: microphone, whisperEngine: nil, textInserter: TextInsertionService(),
                                 soundService: SoundService(enabled: { false }), settings: AppSettings.shared,
                                 voiceQuestions: island, cloudEngine: engine, openMicrophoneSettings: {},
                                 proxyAvailable: { true })
    }

    private func spin(until done: () -> Bool, within seconds: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private func history() throws -> HistoryService {
        HistoryService(container: try ModelContainer(for: Schema(versionedSchema: MetaWhispSchemaV10.self),
                                                     configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }

    private func dictations(in history: HistoryService) throws -> [HistoryItem] {
        try history.modelContainer.mainContext.fetch(FetchDescriptor<HistoryItem>())
    }

    /// One dictation of `recording`, from the key press to its end.
    private func dictate(_ recording: [Float], to engine: SilenceFillingEngine,
                         history: HistoryService? = nil) -> TranscriptionCoordinator {
        let microphone = FakeMicrophone()
        microphone.recording = recording
        let flow = coordinator(microphone, engine)
        flow.historyService = history
        flow.startPTT()
        flow.stopPTT()
        spin(until: { flow.stage == .idle })
        return flow
    }

    /// A fan or a busy room: loud enough to pass every level check (RMS above 0.003), and no voice in it.
    private func noisyRoom(_ seconds: Double) -> [Float] {
        SpokenAudio.roomNoise(seconds).map { $0 * 3 }
    }

    // MARK: - Nothing said

    func testAPressWithNothingSaidSendsNothingAndLeavesNoText() throws {
        let engine = SilenceFillingEngine(said: "When can you send the proposal?")
        let kept = try history()
        let flow = dictate(noisyRoom(2), to: engine, history: kept)
        XCTAssertEqual(engine.received.count, 0, "no audio reached the recognizer")
        XCTAssertNil(flow.lastResult, "no text came of it")
        XCTAssertNil(flow.lastError, "a press with nothing said ends quietly")
        XCTAssertEqual(try dictations(in: kept).count, 0, "and nothing was saved")
    }

    /// A voice question still ends — the island never hangs — and nothing is asked.
    func testAVoiceQuestionWithNothingSaidEndsWithoutAnAsk() {
        let engine = SilenceFillingEngine(said: "What is on my screen?")
        let microphone = FakeMicrophone()
        microphone.recording = noisyRoom(2)
        let flow = coordinator(microphone, engine)
        flow.startVoiceQuestion()
        flow.stopVoiceQuestion()
        spin(until: { if case .error = self.island.phase { return true } else { return false } })
        XCTAssertEqual(island.phase, .error(text: "No speech heard."))
        XCTAssertEqual(engine.received.count, 0)
    }

    // MARK: - Silence after the words

    /// A dictation held past its last word reaches the recognizer whole, words and silence. Owner, 2026-12-03
    /// («davai»): cutting the silence cut his own words, so a filler written over a held key's tail is the accepted
    /// cost until a voice detector is proven on his microphone (TASK-7).
    func testADictationHeldPastTheLastWordReachesTheRecognizerWhole() {
        let engine = SilenceFillingEngine(said: "When can you send the proposal?")
        let recording = SpokenAudio.question + noisyRoom(3)
        _ = dictate(recording, to: engine)
        XCTAssertEqual(engine.received.count, 1)
        XCTAssertEqual(engine.received.first, recording, "every word and the silence after it reached the recognizer")
    }

    /// AC #3: the same words, said, are kept — the check is on the sound, not on the words.
    func testASentenceThatSaysThePhraseIsKept() throws {
        let said = "We stop here, to be continued tomorrow morning."
        let engine = SilenceFillingEngine(said: said)
        let kept = try history()
        let flow = dictate(SpokenAudio.question, to: engine, history: kept)
        XCTAssertEqual(flow.lastResult?.text, said)
        XCTAssertEqual(try dictations(in: kept).map(\.displayText), [said])
    }

    /// The Library and the statistics still count what was recorded, not only what was sent.
    func testTheLibraryKeepsTheWholeRecordingsLength() throws {
        let recording = SpokenAudio.question + noisyRoom(3)
        let kept = try history()
        _ = dictate(recording, to: SilenceFillingEngine(said: "When can you send the proposal?"), history: kept)
        let saved = try dictations(in: kept)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved.first?.audioDuration ?? 0, Double(recording.count) / 16_000, accuracy: 0.001)
    }

    /// A transcription that fails keeps the recording as it was made, silence and all, in the Recovery folder.
    func testAFailedTranscriptionKeepsTheWholeRecording() {
        let recording = SpokenAudio.question + noisyRoom(3)
        let engine = SilenceFillingEngine(said: "When can you send the proposal?", fails: true)
        let microphone = FakeMicrophone()
        microphone.recording = recording
        let flow = coordinator(microphone, engine)
        var kept: [[Float]] = []
        flow.saveRecoveryAudio = { samples in
            kept.append(samples)
            return URL(fileURLWithPath: "/tmp/kept.wav")
        }
        flow.startPTT()
        flow.stopPTT()
        spin(until: { flow.stage == .idle })
        XCTAssertEqual(engine.received.count, 1)
        XCTAssertEqual(kept, [recording])
    }

    // MARK: - Closed while the speech is looked for

    /// Codex review P1: a question closed with Esc while its speech is looked for frees the coordinator at once;
    /// the next question records. The old check's verdict, no speech, must leave that recording alone — it used to
    /// set the stage to idle under it, and the next key release found nothing recording to stop.
    func testANoSpeechVerdictForAClosedQuestionLeavesTheNextRecordingAlone() {
        let microphone = FakeMicrophone()
        microphone.recording = noisyRoom(2)
        let flow = coordinator(microphone, SilenceFillingEngine(said: "What is on my screen?"))
        let check = HeldSpeechCheck()
        flow.speechIn = check.check
        flow.startVoiceQuestion()
        flow.stopVoiceQuestion()
        spin(until: { check.isWaiting })
        XCTAssertTrue(check.isWaiting, "the check is under way")
        island.dismiss()
        XCTAssertEqual(flow.stage, .idle, "free at once")
        flow.startVoiceQuestion()
        XCTAssertEqual(flow.stage, .recording)
        check.answer(nil)
        spin(until: { flow.stage != .recording }, within: 0.3)
        XCTAssertEqual(flow.stage, .recording, "the old verdict leaves the new recording alone")
        XCTAssertEqual(island.phase, .listening)
    }

    /// The paired case: a closed question whose recording held speech sends nothing either.
    func testASpeechVerdictForAClosedQuestionSendsNothing() {
        let engine = SilenceFillingEngine(said: "What is on my screen?")
        let flow = coordinator(FakeMicrophone(), engine)
        let check = HeldSpeechCheck()
        flow.speechIn = check.check
        flow.startVoiceQuestion()
        flow.stopVoiceQuestion()
        spin(until: { check.isWaiting })
        XCTAssertTrue(check.isWaiting, "the check is under way")
        island.dismiss()
        check.answer(SpokenAudio.question)
        spin(until: { false }, within: 0.2)
        XCTAssertEqual(engine.received.count, 0)
    }
}

/// A speech check that answers when the test says so.
final class HeldSpeechCheck: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<[Float]?, Never>?

    var isWaiting: Bool { lock.withLock { waiting != nil } }

    @Sendable func check(_ samples: [Float]) async -> [Float]? {
        await withCheckedContinuation { continuation in
            lock.withLock { waiting = continuation }
        }
    }

    func answer(_ speech: [Float]?) {
        let continuation = lock.withLock { () -> CheckedContinuation<[Float]?, Never>? in
            defer { waiting = nil }
            return waiting
        }
        continuation?.resume(returning: speech)
    }
}

/// Whisper as the owner's history shows it: it writes the words for speech, and
/// a filler for what holds none — the whole text for a recording without a
/// voice, an ending for a long quiet tail.
final class SilenceFillingEngine: TranscriptionEngine, @unchecked Sendable {
    static let filler = "To be continued..."

    let name = "Silence-filling engine"
    let isModelLoaded = true
    private let said: String
    private let fails: Bool
    private let lock = NSLock()
    private var receivedValue: [[Float]] = []

    init(said: String, fails: Bool = false) {
        self.said = said
        self.fails = fails
    }

    /// Every recording that reached it, as it arrived.
    var received: [[Float]] {
        lock.lock()
        defer { lock.unlock() }
        return receivedValue
    }

    func loadModel(_ modelName: String, progressHandler: (@Sendable (Double) -> Void)?) async throws {}
    func unloadModel() async {}

    func transcribe(audioSamples: [Float], language: String?, promptWords: [String],
                    countUsage: Bool) async throws -> TranscriptionResult {
        lock.lock()
        receivedValue.append(audioSamples)
        lock.unlock()
        if fails { throw URLError(.networkConnectionLost) }
        let text: String
        if !Self.holdsVoice(audioSamples[...]) {
            text = Self.filler
        } else if Self.holdsVoice(audioSamples.suffix(24_000)) {
            text = said
        } else {
            text = said + " " + Self.filler
        }
        return TranscriptionResult(text: text, language: "en", duration: Double(audioSamples.count) / 16_000,
                                   processingTime: 0.1, segments: [])
    }

    /// A voice peaks far above room noise; room noise here never passes 0.006.
    private static func holdsVoice(_ samples: ArraySlice<Float>) -> Bool {
        samples.contains { abs($0) > 0.05 }
    }
}
