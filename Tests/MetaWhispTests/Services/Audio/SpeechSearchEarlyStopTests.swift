import XCTest
@testable import MetaWhisp

/// TASK-74 step 2 — a recording's speech is looked for only until the first window that is speech; "no speech" still waits
/// for the whole recording. The classifier's one load is shared and started by whichever comes first.
final class SpeechSearchEarlyStopTests: XCTestCase {
    /// A window source that scores by script: after the n-th second fed it has `perSecond[n-1]` new windows, and
    /// `onComplete` once the recording is ended. It counts what it was fed.
    private final class ScriptedWindows: SpeechWindowSource {
        var perSecond: [Double]
        var onComplete: [Double]
        var failAtSecond: Int?
        private(set) var secondsFed = 0
        private(set) var completed = false
        private(set) var windows: [SpeechInRecording.Window] = []
        private(set) var failure: Error?

        init(perSecond: [Double], onComplete: [Double] = [], failAtSecond: Int? = nil) {
            self.perSecond = perSecond
            self.onComplete = onComplete
            self.failAtSecond = failAtSecond
        }

        func analyze(_ samples: UnsafeBufferPointer<Float>, at position: Int) throws {
            secondsFed += 1
            if secondsFed == failAtSecond { failure = NSError(domain: "classifier", code: 1) }
            let score = secondsFed <= perSecond.count ? perSecond[secondsFed - 1] : 0
            let start = Double(secondsFed) - 1
            windows.append(SpeechInRecording.Window(start: start, end: start + 1, speech: score))
        }

        func complete() {
            completed = true
            for score in onComplete { windows.append(SpeechInRecording.Window(start: 0, end: 1, speech: score)) }
        }
    }

    private func recording(seconds: Int) -> [Float] {
        (0..<(seconds * 16_000)).map { Float($0 % 97) / 1_000 }
    }

    func testSpeechInTheFirstSecondsStopsEarly() {
        let audio = recording(seconds: 50)
        let source = ScriptedWindows(perSecond: [0.01, 0.9])
        let kept = SpeechInRecording.speechOnly(audio, source: { _ in source })
        XCTAssertEqual(kept, audio, "the recording still goes whole")
        XCTAssertEqual(source.secondsFed, 2, "2 of 50 seconds were listened to")
        XCTAssertFalse(source.completed)
    }

    func testSpeechOnlyInTheLastSecondIsFound() {
        let audio = recording(seconds: 50)
        let source = ScriptedWindows(perSecond: [], onComplete: [0.8])
        XCTAssertEqual(SpeechInRecording.speechOnly(audio, source: { _ in source }), audio)
        XCTAssertEqual(source.secondsFed, 51, "every second and the padding were fed")
        XCTAssertTrue(source.completed, "the late window came only with the end of the analysis")
    }

    func testNoSpeechIsDecidedOnlyAfterTheWholeRecording() {
        let source = ScriptedWindows(perSecond: Array(repeating: 0.29, count: 51))
        XCTAssertNil(SpeechInRecording.speechOnly(recording(seconds: 50), source: { _ in source }))
        XCTAssertEqual(source.secondsFed, 51)
        XCTAssertTrue(source.completed)
    }

    func testAScoreJustBelowTheThresholdDoesNotStopTheSearch() {
        let source = ScriptedWindows(perSecond: [0.29, 0.29, SpeechInRecording.threshold])
        XCTAssertNotNil(SpeechInRecording.speechOnly(recording(seconds: 10), source: { _ in source }))
        XCTAssertEqual(source.secondsFed, 3, "it stopped at the first window at the threshold, not before")
    }

    func testClassifierFailureSendsTheWholeRecording() {
        let audio = recording(seconds: 5)
        XCTAssertEqual(SpeechInRecording.speechOnly(audio, source: { _ in throw NSError(domain: "classifier", code: 2) }),
                       audio, "a classifier that cannot be made sends the recording whole")
        let failing = ScriptedWindows(perSecond: [], failAtSecond: 2)
        XCTAssertEqual(SpeechInRecording.speechOnly(audio, source: { _ in failing }), audio,
                       "a classifier that fails midway sends the recording whole")
        XCTAssertEqual(failing.secondsFed, 2, "and nothing more is fed to it")
    }

    func testAnEmptyRecordingHasNoSpeechAndAsksNoClassifier() {
        var made = false
        XCTAssertNil(SpeechInRecording.speechOnly([], source: { _ in made = true; return ScriptedWindows(perSecond: []) }))
        XCTAssertFalse(made)
    }

    // MARK: - The shared load

    /// A load that counts its runs and takes `seconds`.
    private final class CountingLoad: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        let seconds: Double
        init(seconds: Double) { self.seconds = seconds }
        var runs: Int { lock.lock(); defer { lock.unlock() }; return count }
        func run() {
            lock.lock(); count += 1; lock.unlock()
            Thread.sleep(forTimeInterval: seconds)
        }
    }

    func testTwoRecordingsDuringWarmUpShareOneWarmUp() async {
        let load = CountingLoad(seconds: 0.3)
        let warmUp = SpeechWarmUp(load: { load.run() })
        await warmUp.start()
        async let first: Void = warmUp.ready()
        async let second: Void = warmUp.ready()
        _ = await (first, second)
        await warmUp.ready()
        XCTAssertEqual(load.runs, 1, "one load for the launch timer and both recordings")
    }

    func testACheckDoesNotWaitForTheLaunchTimer() async {
        let load = CountingLoad(seconds: 0.05)
        let warmUp = SpeechWarmUp(load: { load.run() })
        warmUp.startAfterLaunch(delay: .seconds(60))
        let clock = ContinuousClock()
        let waited = await clock.measure { await warmUp.ready() }
        XCTAssertLessThan(waited, .seconds(2), "the first recording starts the load itself")
        XCTAssertEqual(load.runs, 1)
    }

    /// The real classifier, not a script: Apple does not promise a window's score is in by the time `analyze` returns
    /// (Codex review, TASK-74 step 2), so this checks the search still stops soon after the speech on a real recording.
    func testTheRealClassifierStopsSoonAfterTheSpeech() throws {
        let counting = try CountingClassifier()
        let recording = SpokenAudio.question + SpokenAudio.roomNoise(50)
        XCTAssertEqual(SpeechInRecording.speechOnly(recording, source: { _ in counting }), recording)
        XCTAssertLessThanOrEqual(counting.secondsFed, 4, "speech in the first 1.3 s is found within a few seconds of 51")
        XCTAssertFalse(counting.completed, "found before the end")
        XCTAssertNil(counting.failure, "found by the classifier, not by its failure sending the recording whole")
        XCTAssertTrue(counting.windows.contains { $0.speech >= SpeechInRecording.threshold }, "a window was speech")
    }

    func testTheRealClassifierLoadsOnceAndStillJudges() async {
        await SpeechWarmUp.shared.ready()
        XCTAssertEqual(SpeechInRecording.speechOnly(SpokenAudio.question), SpokenAudio.question)
        XCTAssertNil(SpeechInRecording.speechOnly(SpokenAudio.roomNoise(3)))
    }
}

/// The real classifier, counting the seconds it is fed.
private final class CountingClassifier: SpeechWindowSource {
    private let real: SpeechInRecording.Classifier
    private(set) var secondsFed = 0
    private(set) var completed = false

    init() throws { real = try SpeechInRecording.Classifier(sampleRate: 16_000) }

    func analyze(_ samples: UnsafeBufferPointer<Float>, at position: Int) throws {
        secondsFed += 1
        try real.analyze(samples, at: position)
    }

    func complete() {
        completed = true
        real.complete()
    }

    var windows: [SpeechInRecording.Window] { real.windows }
    var failure: Error? { real.failure }
}
