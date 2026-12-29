import SwiftData
import XCTest
@testable import MetaWhisp

/// C6 / PRD P0 3 — the practice's text exists in its own window and nowhere
/// else: no clipboard, history, export, recovery audio or insertion, on
/// success, error and cancel alike. The dictation pipeline is wired beside it,
/// sharing its engine, with a spy for recovery audio and a history of its own;
/// its clipboard and insertion paths both leave `lastResult` behind, and the
/// source guard below keeps the practice from holding any of them. Nothing
/// here can paste: auto-paste is off. An attempt cancelled or ended drops what
/// comes back late.
@MainActor
final class PracticeRecorderTests: XCTestCase {
    private var savedEngine = ""
    private var savedAutoSubmit = true
    private var recoverySaves = 0
    private var history: HistoryService!
    private var engine: PracticeEngine!
    private var dictation: TranscriptionCoordinator!
    private var capture: CaptureArbiter!

    /// Codex app review 1, P2 11 — a pause left in this process's defaults would send the practice to an on-device
    /// engine these tests do not have, and a failure test would pass without transcribing: none stands here.
    private var savedPause: CloudDictationPause.Mark?

    override func setUpWithError() throws {
        savedPause = CloudDictationPause.mark
        CloudDictationPause.mark = nil
        savedEngine = AppSettings.shared.transcriptionEngine
        savedAutoSubmit = AppSettings.shared.autoSubmit
        AppSettings.shared.transcriptionEngine = "cloud"   // the spy engine stands in for the cloud one
        AppSettings.shared.autoSubmit = false
        recoverySaves = 0
        let container = try ModelContainer(for: Schema(versionedSchema: MetaWhispSchemaV10.self),
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        history = HistoryService(container: container)
        engine = PracticeEngine()
        dictation = TranscriptionCoordinator(recorder: FakeMicrophone(), whisperEngine: nil,
                                             textInserter: TextInsertionService(),
                                             soundService: SoundService(enabled: { false }), settings: AppSettings.shared,
                                             voiceQuestions: VoiceQuestionState(), cloudEngine: engine,
                                             openMicrophoneSettings: {},
                                             proxyAvailable: { true })   // A4: cloud in use needs Pro or a key
        dictation.historyService = history
        dictation.saveRecoveryAudio = { [unowned self] _ in recoverySaves += 1; return nil }
        capture = CaptureArbiter(busyElsewhere: { false })
        dictation.captureArbiter = capture
    }

    override func tearDownWithError() throws {
        engine.finish()
        CloudDictationPause.mark = savedPause
        AppSettings.shared.transcriptionEngine = savedEngine
        AppSettings.shared.autoSubmit = savedAutoSubmit
    }

    private func practice(_ microphone: FakeMicrophone? = nil) -> PracticeRecorder {
        let flow = dictation!
        let practice = PracticeRecorder(microphone: microphone ?? FakeMicrophone(), engine: { flow.activeEngine }, arbiter: capture,
                                        language: { nil })
        practice.begin()
        return practice
    }

    private func settle(_ practice: PracticeRecorder) {
        let deadline = Date().addingTimeInterval(2)
        while practice.phase == .transcribing, !engine.isWaiting, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    /// Nothing reached any sink a dictation writes to.
    private func assertNothingLeftThePractice(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(recoverySaves, 0, "recovery audio", file: file, line: line)
        XCTAssertEqual(try ModelContext(history.modelContainer).fetchCount(FetchDescriptor<HistoryItem>()), 0,
                       "history — and the export that follows a saved item", file: file, line: line)
        XCTAssertNil(dictation.lastResult, "the clipboard and insertion paths both set it", file: file, line: line)
        XCTAssertNil(dictation.lastError, file: file, line: line)
        XCTAssertEqual(dictation.stage, .idle, file: file, line: line)
    }

    // MARK: - Every path keeps nothing

    func testAResultStaysInThePractice() throws {
        let practice = practice()
        practice.toggle()
        practice.toggle()
        settle(practice)
        XCTAssertEqual(practice.phase, .result("what is on my screen"))
        try assertNothingLeftThePractice()
    }

    func testAFailedTranscriptionKeepsNoAudio() throws {
        engine.error = URLError(.notConnectedToInternet)
        let practice = practice()
        practice.toggle()
        practice.toggle()
        settle(practice)
        guard case .failed = practice.phase else { return XCTFail("\(practice.phase)") }
        XCTAssertEqual(engine.billed.count, 1, "the failure is the engine's, not a missing engine")
        try assertNothingLeftThePractice()
    }

    func testACancelledAttemptKeepsNothingAndDropsItsLateResult() throws {
        engine.holds = true
        let practice = practice()
        practice.toggle()
        practice.toggle()
        settle(practice)
        XCTAssertTrue(engine.isWaiting)
        practice.cancel()
        XCTAssertEqual(practice.phase, .ready)
        engine.finish()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(practice.phase, .ready, "a result for a cancelled attempt never lands")
        try assertNothingLeftThePractice()
    }

    func testEndingTheScreenDropsALateResult() throws {
        engine.holds = true
        let practice = practice()
        practice.toggle()
        practice.toggle()
        settle(practice)
        practice.end()
        engine.finish()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        if case .result = practice.phase { XCTFail("the late result landed after the screen ended") }
        try assertNothingLeftThePractice()
    }

    /// Step-1 review #5: the screen goes away mid-transcription without
    /// end() — the held transcription must keep nothing alive, and capture and
    /// the lease come back.
    func testDroppingAPracticeMidTranscriptionGivesCaptureAndTheLeaseBack() {
        engine.holds = true
        var busy: [Bool] = []
        capture.onPracticeBusy = { busy.append($0) }
        var practice: PracticeRecorder? = self.practice()
        practice?.toggle()
        practice?.toggle()
        settle(practice!)
        XCTAssertTrue(engine.isWaiting)
        weak var gone = practice
        practice = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNil(gone, "the transcription keeps no practice alive")
        // Read before anything asks the arbiter: asking settles the claim too.
        XCTAssertEqual(busy.last, false, "the lease goes idle unasked")
        XCTAssertNil(capture.refusal, "capture is back")
        engine.finish()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNil(capture.refusal)
    }

    /// The same for a screen that goes away while listening: its microphone
    /// stops, so nothing keeps recording beside the next dictation.
    func testDroppingAListeningPracticeStopsItsMicrophone() {
        let microphone = FakeMicrophone()
        var busy: [Bool] = []
        capture.onPracticeBusy = { busy.append($0) }
        var practice: PracticeRecorder? = self.practice(microphone)
        practice?.toggle()
        XCTAssertTrue(microphone.isRecording)
        practice = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertFalse(microphone.isRecording, "the microphone stopped with the screen")
        XCTAssertEqual(busy.last, false, "the lease goes idle unasked")
    }

    /// Round-2 N3: the practice microphone is one the app keeps, so the next
    /// practice records on the same one. An ended practice's teardown must
    /// not stop the recording that came after it.
    func testAnEndedPracticeGoingAwayLeavesTheNextRecordingOnTheSameMicrophone() {
        let microphone = FakeMicrophone()
        var old: PracticeRecorder? = self.practice(microphone)
        old?.toggle()
        old?.end()
        weak var gone = old
        let next = self.practice(microphone)
        next.toggle()
        XCTAssertTrue(microphone.isRecording)
        old = nil
        XCTAssertNil(gone)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(microphone.isRecording, "the next recording keeps running")
        XCTAssertEqual(next.phase, .listening)
        next.end()
    }

    /// A practice dropped without `end()` stops only the recording it was
    /// listening in: not one the microphone has moved on to since…
    func testATeardownLeavesARecordingTheMicrophoneMovedOnTo() throws {
        let microphone = FakeMicrophone()
        var old: PracticeRecorder? = self.practice(microphone)
        old?.toggle()
        _ = microphone.stop()
        try microphone.start()                 // another recording on the app's microphone
        old = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(microphone.isRecording, "not the practice's recording")
    }

    /// …but its own, even while a device change has paused it: the follow
    /// waiting to resume it would otherwise bring it back with no one to stop it.
    func testATeardownStopsItsOwnRecordingThatADeviceChangePaused() {
        let microphone = FakeMicrophone()
        var old: PracticeRecorder? = self.practice(microphone)
        old?.toggle()
        microphone.isRecording = false         // the input went away; the follow waits for the next one
        let stops = microphone.stops
        old = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(microphone.stops, stops + 1, "stopped, and the follow with it")
    }

    /// TASK-26 — a practice is sent as a dictation. The server counts all it transcribes (a client's flag no longer
    /// makes audio free), and audio flagged as a meeting's is refused on the $5 plan, so the practice is a dictation.
    /// TASK-74 step 2 — the speech search can still be running when the attempt is cancelled: what it finds then asks the
    /// recognizer nothing, and nothing is kept.
    func testPracticeRecorderCancelledDuringTheSearchSendsNothing() throws {
        let search = HeldSearch()
        let flow = dictation!
        let practice = PracticeRecorder(microphone: FakeMicrophone(), engine: { flow.activeEngine }, arbiter: capture,
                                        language: { nil }, speechIn: { samples in await search.hold(samples) })
        practice.begin()
        practice.toggle()
        practice.toggle()
        let deadline = Date().addingTimeInterval(2)
        while !search.isHeld, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(search.isHeld, "the search is under way")
        practice.cancel()
        search.release()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(engine.billed, [], "the speech found after the cancel reached no recognizer")
        XCTAssertEqual(practice.phase, .ready)
        try assertNothingLeftThePractice()
    }

    func testThePracticeIsSentAsADictation() {
        let practice = practice()
        practice.toggle()
        practice.toggle()
        settle(practice)
        XCTAssertEqual(engine.billed, [true])
    }

    // MARK: - No speech

    func testATapTooShortOrTooQuietIsNoSpeechAndTranscribesNothing() {
        for recording in [Array(repeating: Float(0.1), count: 3_000), Array(repeating: Float(0.0001), count: 16_000)] {
            let microphone = FakeMicrophone()
            microphone.recording = recording
            let practice = practice(microphone)
            practice.toggle()
            practice.toggle()
            XCTAssertEqual(practice.phase, .noSpeech)
            practice.end()
        }
        XCTAssertEqual(engine.billed, [], "nothing was sent")
    }

    /// TASK-7: a press with nothing said, over a room loud enough to pass the level checks, sends nothing — the
    /// recognizer would write a filler for it.
    func testAPressWithNothingSaidIsNoSpeechAndSendsNothing() {
        let microphone = FakeMicrophone()
        microphone.recording = SpokenAudio.roomNoise(2).map { $0 * 3 }
        let practice = practice(microphone)
        practice.toggle()
        practice.toggle()
        let deadline = Date().addingTimeInterval(3)
        while practice.phase == .transcribing, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(practice.phase, .noSpeech)
        XCTAssertEqual(engine.billed, [], "nothing was sent")
    }

    /// A practice held past its last word reaches the recognizer whole, as a dictation does (owner, 2026-12-03:
    /// cutting the silence cut his words; TASK-7).
    func testAPracticeHeldPastTheLastWordReachesTheRecognizerWhole() {
        let filling = SilenceFillingEngine(said: "When can you send the proposal?")
        let microphone = FakeMicrophone()
        microphone.recording = SpokenAudio.question + SpokenAudio.roomNoise(3).map { $0 * 3 }
        let practice = PracticeRecorder(microphone: microphone, engine: { filling }, arbiter: capture,
                                        language: { nil })
        practice.begin()
        practice.toggle()
        practice.toggle()
        let deadline = Date().addingTimeInterval(3)
        while practice.phase == .transcribing, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(filling.received.count, 1)
        XCTAssertEqual(filling.received.first, microphone.recording, "the whole practice reached the recognizer")
        practice.end()
    }

    /// Codex review P2: a screen dropped while its speech is looked for sends nothing once speech is found — the
    /// recognizer is not asked for a practice that is gone.
    func testAPracticeDroppedWhileItsSpeechIsLookedForSendsNothing() {
        let check = HeldSpeechCheck()
        var practice: PracticeRecorder? = PracticeRecorder(microphone: FakeMicrophone(), engine: { [engine] in engine },
                                                           arbiter: capture, language: { nil }, speechIn: check.check)
        practice?.begin()
        practice?.toggle()
        practice?.toggle()
        let deadline = Date().addingTimeInterval(2)
        while !check.isWaiting, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(check.isWaiting, "the check is under way")
        weak var gone = practice
        practice = nil
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNil(gone, "the check keeps no practice alive")
        check.answer(SpokenAudio.question)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(engine.billed, [], "nothing was sent")
    }

    func testADeadMicrophoneSaysSo() {
        let microphone = FakeMicrophone()
        microphone.recording = Array(repeating: 0, count: 16_000)
        let practice = practice(microphone)
        practice.toggle()
        practice.toggle()
        XCTAssertEqual(practice.phase, .failed(AudioRecordingService.deadMicMessage))
    }

    /// Dictation's capture path judges a microphone that delivered nothing by the clock and says so after the
    /// recording (59a8953): an empty recording with that verdict is the dead microphone, as dictation says it —
    /// never "No speech detected. Try again a little closer to the microphone."
    func testAnEmptyRecordingFromAMicrophoneJudgedDeadSaysSo() {
        let microphone = FakeMicrophone()
        microphone.recording = []
        microphone.micHealthError = AudioRecordingService.deadMicMessage
        let practice = practice(microphone)
        practice.toggle()
        practice.toggle()
        XCTAssertEqual(practice.phase, .failed(AudioRecordingService.deadMicMessage))
        XCTAssertEqual(engine.billed, [], "nothing was sent")
    }

    /// The paired case: an empty recording with no verdict is a tap too short, no speech.
    func testAnEmptyRecordingWithoutAVerdictIsNoSpeech() {
        let microphone = FakeMicrophone()
        microphone.recording = []
        let practice = practice(microphone)
        practice.toggle()
        practice.toggle()
        XCTAssertEqual(practice.phase, .noSpeech)
    }

    func testWhatTheFiltersCatchIsNoSpeech() throws {
        for text in ["", "♪♪♪", "Subtitles by DimaTorzok"] {
            engine.text = text
            let practice = practice()
            practice.toggle()
            practice.toggle()
            settle(practice)
            XCTAssertEqual(practice.phase, .noSpeech, text)
            practice.end()
        }
        try assertNothingLeftThePractice()
    }

    // MARK: - Dictation's capture

    /// The practice records the way dictation and meetings record: the input alone (`InputOnlyCapture`). Since
    /// ITER-086 the recorder has no other way to capture — no AVAudioEngine tap, which a Bluetooth headset reset until
    /// it recorded nothing (59a8953) and a call ending held for eight minutes on the main thread (2026-11-24).
    func testEveryRecordingCapturesTheInputAlone() throws {
        let recorder = try OnboardingWindowTests.codeLines(of: "Services/Audio/AudioRecordingService.swift")
        XCTAssertFalse(recorder.contains { $0.contains("installTap(") }, "no engine tap in the recorder")
        let app = try OnboardingWindowTests.codeLines(of: "App/AppDelegate.swift")
        XCTAssertTrue(app.contains { $0.contains("microphone: practiceMic") }, "and the onboarding gets the practice's")
    }

    // MARK: - The source holds no way out

    /// Nothing in the practice can reach a clipboard, the history, an export,
    /// the recovery folder or the focused app.
    func testThePracticeHoldsNothingThatKeepsOrDeliversText() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Services/System/PracticeRecorder.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        for sink in ["NSPasteboard", "saveSuspectToClipboard", "TextInsertionService", "insertWhenSent", "historyService",
                     "HistoryService", "saveSamplesAsWav", "saveRecoveryAudio", "recoveryDirectory", "exportHistoryItem",
                     "ObsidianExporter", "conversationGrouper", "lastResult"] {
            XCTAssertFalse(source.contains(sink), "PracticeRecorder.swift mentions \(sink)")
        }
    }
}

/// The engine dictation and the practice share: answers at once or when told,
/// or fails, and records whether each call was billed.
final class PracticeEngine: TranscriptionEngine, @unchecked Sendable {
    let name = "Practice engine"
    let isModelLoaded = true
    private let lock = NSLock()
    private var held: CheckedContinuation<TranscriptionResult, Error>?
    private var _billed: [Bool] = []
    private var _holds = false
    private var _error: Error?
    private var _text = "what is on my screen"

    var holds: Bool {
        get { lock.withLock { _holds } }
        set { lock.withLock { _holds = newValue } }
    }
    var error: Error? {
        get { lock.withLock { _error } }
        set { lock.withLock { _error = newValue } }
    }
    var text: String {
        get { lock.withLock { _text } }
        set { lock.withLock { _text = newValue } }
    }
    var billed: [Bool] { lock.withLock { _billed } }
    var isWaiting: Bool { lock.withLock { held != nil } }

    func loadModel(_ modelName: String, progressHandler: (@Sendable (Double) -> Void)?) async throws {}
    func unloadModel() async {}

    func transcribe(audioSamples: [Float], language: String?, promptWords: [String],
                    countUsage: Bool) async throws -> TranscriptionResult {
        let (holds, error) = lock.withLock { () -> (Bool, Error?) in
            _billed.append(countUsage)
            return (_holds, _error)
        }
        if let error { throw error }
        if !holds { return result }
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { held = continuation }
        }
    }

    func finish() {
        let continuation = lock.withLock { () -> CheckedContinuation<TranscriptionResult, Error>? in
            defer { held = nil }
            return held
        }
        continuation?.resume(returning: result)
    }

    private var result: TranscriptionResult {
        TranscriptionResult(text: text, language: "en", duration: 1, processingTime: 0.1, segments: [])
    }
}

/// A speech search that holds until released, then finds the whole recording to be speech.
final class HeldSearch: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Void, Never>?
    private var released = false

    var isHeld: Bool { lock.withLock { waiting != nil } }

    func hold(_ samples: [Float]) async -> [Float]? {
        await withCheckedContinuation { continuation in
            let resume = lock.withLock { () -> Bool in
                if released { return true }
                waiting = continuation
                return false
            }
            if resume { continuation.resume() }
        }
        return samples
    }

    func release() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            defer { waiting = nil }
            return waiting
        }
        continuation?.resume()
    }
}
