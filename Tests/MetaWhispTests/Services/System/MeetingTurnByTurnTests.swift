import XCTest
@testable import MetaWhisp

/// TASK-54 — a meeting on an engine whose answer carries no phrase times (gpt-transcribe on the user's own OpenAI
/// key, after whisper-1 is shut down on 2027-02-26).
///
/// The finalize pass sorts Me and Them by each answer's phrase times; without them every chunk is one line, so a
/// 150 s chunk would read as 2.5 minutes of Me, then 2.5 minutes of Them. The channel is cut at its silences longer
/// than 2 s instead — the silence cutter's own definition — so each chunk is a turn, and a short reply goes on its own
/// with its own time (a 0.44 s "Yes." came back from gpt-transcribe live, 2026-12-10).
@MainActor
final class MeetingTurnByTurnTests: XCTestCase {

    private let rate = 16_000
    private func speech(_ seconds: Double) -> [Float] { [Float](repeating: 0.1, count: Int(seconds * Double(rate))) }
    private func silence(_ seconds: Double) -> [Float] { [Float](repeating: 0, count: Int(seconds * Double(rate))) }

    // MARK: - The cut

    func testAChannelIsCutInTheMiddleOfASilenceLongerThanTwoSecondsAndKeepsEverySample() {
        let channel = speech(1) + silence(5) + speech(1)
        let pieces = AppDelegate.splitAtLongSilences(samples: channel, maxChunkSec: 150)
        XCTAssertEqual(pieces.count, 2)
        XCTAssertEqual(pieces.first?.count, Int(3.5 * Double(rate)), "the middle of the 5 s silence")
        XCTAssertEqual(pieces.flatMap { $0 }, channel)
    }

    func testAPauseOfTwoSecondsOrLessIsNotCut() {
        let channel = speech(1) + silence(2) + speech(1)
        XCTAssertEqual(AppDelegate.splitAtLongSilences(samples: channel, maxChunkSec: 150).count, 1)
    }

    func testSilenceAtTheStartOrTheEndIsNotCutOff() {
        let channel = silence(3) + speech(1) + silence(3)
        XCTAssertEqual(AppDelegate.splitAtLongSilences(samples: channel, maxChunkSec: 150), [channel])
    }

    func testATurnLongerThanTheChunkLimitIsSplitAsBefore() {
        let channel = speech(12)
        let pieces = AppDelegate.splitAtLongSilences(samples: channel, maxChunkSec: 5)
        XCTAssertEqual(pieces, AppDelegate.splitOnSilenceBoundaries(samples: channel, targetChunkSec: 5, searchWindowSec: 15))
        XCTAssertEqual(pieces.flatMap { $0 }, channel)
    }

    // MARK: - Through the finalize pass

    /// Me says "let us start" at 0 s; Them asks "are you ready" at 2 s; Me answers "yes" (0.44 s) at 6 s.
    private var mic: [Float] { speech(1) + silence(5) + speech(0.44) + silence(1) }
    private var system: [Float] { silence(2) + speech(2) + silence(3.44) }

    func testWithoutPhraseTimesTheAnswerComesAfterTheQuestion() async {
        let engine = Untimed()
        let dual = await AppDelegate.transcribeMeetingDualStream(mic: mic, system: system, engine: { engine },
                                                                 saveRecovery: { _ in nil })
        XCTAssertEqual(dual.text, "Me: let us start\nThem: are you ready\nMe: yes")
        XCTAssertEqual(dual.failedChunks, 0)
    }

    func testAnEngineThatTimesItsPhrasesKeepsTodaysChunks() async {
        let engine = Untimed(timed: true)
        _ = await AppDelegate.transcribeMeetingDualStream(mic: mic, system: system, engine: { engine },
                                                          saveRecovery: { _ in nil })
        XCTAssertEqual(engine.calls.count, 2, "one chunk a channel, as before")
    }

    /// A long turn, a pause, then a short reply: the reply is its own chunk and is sent, not dropped as too short.
    func testAShortReplyAfterALongTurnIsSent() async {
        let engine = Untimed()
        let channel = speech(148) + silence(3) + speech(0.44)
        let result = await AppDelegate.transcribeStreamChunked(samples: channel, engine: { engine }, speaker: .me,
                                                               countUsage: false, saveRecovery: { _ in nil })
        XCTAssertEqual(result.segments.map(\.text), ["are you ready", "yes"])
        XCTAssertEqual(result.failedChunks, 0)
    }

    // MARK: - The shortest piece that is sent

    /// Turn by turn the floor is one 100 ms frame (1600 samples). A piece this short is sent as it is: the edge trim
    /// leaves anything up to two frames alone.
    private func voiced(samples: Int) -> [Float] { [Float](repeating: 0.1, count: samples) }

    private func send(_ channel: [Float], to engine: Untimed) async -> [String] {
        let result = await AppDelegate.transcribeStreamChunked(samples: channel, engine: { engine }, speaker: .me,
                                                               countUsage: false, saveRecovery: { _ in nil })
        return result.segments.map(\.text)
    }

    func testWithoutPhraseTimesAPieceJustOverATenthOfASecondIsSent() async {
        let engine = Untimed()
        let texts = await send(voiced(samples: 1601), to: engine)
        XCTAssertEqual(texts, ["yes"])
        XCTAssertEqual(engine.calls.count, 1)
    }

    func testWithoutPhraseTimesAPieceJustUnderATenthOfASecondIsNotSent() async {
        let engine = Untimed()
        let texts = await send(voiced(samples: 1599), to: engine)
        XCTAssertEqual(texts, [])
        XCTAssertEqual(engine.calls.count, 0)
    }

    /// The lower floor belongs to the untimed route only: Pro, Groq and this Mac still skip under half a second.
    func testWithPhraseTimesATenthOfASecondIsStillNotSent() async {
        let engine = Untimed(timed: true)
        let texts = await send(voiced(samples: 1601), to: engine)
        XCTAssertEqual(texts, [])
        XCTAssertEqual(engine.calls.count, 0)
    }
}

/// Answers like gpt-transcribe: text only. What it hears is told by how long the audio is.
private final class Untimed: TranscriptionEngine, @unchecked Sendable {
    let name = "Untimed"
    let isModelLoaded = true
    let timed: Bool
    private let lock = NSLock()
    private var heard: [Double] = []
    var calls: [Double] { lock.withLock { heard } }
    init(timed: Bool = false) { self.timed = timed }
    func loadModel(_ modelName: String, progressHandler: (@Sendable (Double) -> Void)?) async throws {}
    func unloadModel() async {}
    func answersWithPhraseTimes(countUsage: Bool) async -> Bool { timed }
    func transcribe(audioSamples: [Float], language: String?, promptWords: [String],
                    countUsage: Bool) async throws -> TranscriptionResult {
        let seconds = Double(audioSamples.count) / 16_000
        lock.withLock { heard.append(seconds) }
        let text = seconds < 0.6 ? "yes" : seconds < 1.5 ? "let us start" : "are you ready"
        return TranscriptionResult(text: text, language: "en", duration: seconds, processingTime: 0.1, segments: [])
    }
}
