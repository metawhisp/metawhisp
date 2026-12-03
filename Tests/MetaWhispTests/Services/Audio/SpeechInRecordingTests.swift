import Foundation
import XCTest
@testable import MetaWhisp

/// TASK-7 — what of a recording is speech, and so what reaches the recognizer.
///
/// Whisper writes text for any audio, speech or not: over a silent press, a
/// silent tail or a long pause it wrote a filler the owner never said (the
/// Russian for "To be continued..." since 2026-08-07; dictionary words and
/// "Music" before). A press with no speech at all is not sent. A recording that holds speech goes whole: cutting the
/// silence around and between speech cut the owner's own words (2026-12-03: a 17.8 s dictation sent as 9.5 s ended
/// mid-sentence; words per second of his dictations fell from about 1.75 to 1.1 the day the cutting began).
final class SpeechInRecordingTests: XCTestCase {

    private let rate = 16_000

    private func seconds(_ s: Double) -> Int { Int(s * Double(rate)) }

    /// A recording whose sample i is i itself: what was kept can be read off its values.
    private func numbered(_ duration: Double) -> [Float] {
        (0 ..< seconds(duration)).map { Float($0) }
    }

    private func window(_ start: Double, _ end: Double, _ speech: Double) -> SpeechInRecording.Window {
        SpeechInRecording.Window(start: start, end: end, speech: speech)
    }

    // MARK: - The cutting rules

    /// A press over nothing said — the 63 phrase-only dictations since August, 0.4–22 s long.
    func testARecordingWhereNoWindowHoldsSpeechHasNoSpeech() {
        let windows = [window(0, 1, 0.01), window(0.5, 1.5, 0.2), window(1, 2, 0.0)]
        XCTAssertNil(SpeechInRecording.keep(numbered(2), windows: windows))
    }

    func testARecordingWithNoWindowAtAllHasNoSpeech() {
        XCTAssertNil(SpeechInRecording.keep(numbered(0.5), windows: []))
    }

    /// A recording that holds speech goes whole: what the classifier calls no speech before, after or between its
    /// speech windows may be the speaker's own words, and cutting it lost them (2026-12-03).
    func testARecordingWithSpeechGoesWholeWithItsSilenceAfter() {
        let recording = numbered(6)
        let windows = [window(0, 1, 0.9), window(0.5, 1.5, 0.9), window(1, 2, 0.8), window(1.5, 2.5, 0.9),
                       window(2, 3, 0.7), window(2.5, 3.5, 0.6), window(3, 4, 0.1), window(3.5, 4.5, 0),
                       window(4, 5, 0), window(4.5, 5.5, 0), window(5, 6, 0)]
        XCTAssertEqual(SpeechInRecording.keep(recording, windows: windows), recording)
    }

    func testARecordingWithSpeechGoesWholeWithItsSilenceBefore() {
        let recording = numbered(4)
        let windows = [window(0, 1, 0), window(0.5, 1.5, 0.1), window(1, 2, 0.2), window(1.5, 2.5, 0.8),
                       window(2, 3, 0.9), window(2.5, 3.5, 0.9), window(3, 4, 0.9)]
        XCTAssertEqual(SpeechInRecording.keep(recording, windows: windows), recording)
    }

    /// A long pause is not cut out: the classifier scored part of the owner's speech as none, and joining what was
    /// left garbled his dictation.
    func testALongPauseIsNotCutOut() {
        let recording = numbered(7)
        let windows = [window(0, 1, 0.9), window(0.5, 1.5, 0.9), window(1, 2, 0.6), window(1.5, 2.5, 0.1),
                       window(2, 3, 0), window(2.5, 3.5, 0), window(3, 4, 0), window(3.5, 4.5, 0),
                       window(4, 5, 0.2), window(4.5, 5.5, 0.7), window(5, 6, 0.9), window(5.5, 6.5, 0.9),
                       window(6, 7, 0.9)]
        XCTAssertEqual(SpeechInRecording.keep(recording, windows: windows), recording)
    }

    func testAPauseOfUpToASecondStays() {
        let recording = numbered(4)
        let windows = [window(0, 1, 0.9), window(1, 2, 0.9), window(3, 4, 0.9)]
        XCTAssertEqual(SpeechInRecording.keep(recording, windows: windows), recording)
    }

    /// A window that reaches past the end — a short clip is analysed padded with
    /// silence — keeps the clip, not more than the clip.
    func testAWindowPastTheEndKeepsTheWholeClip() {
        let recording = numbered(0.6)
        XCTAssertEqual(SpeechInRecording.keep(recording, windows: [window(0, 1, 0.9)]), recording)
    }

    // MARK: - The real detector

    func testASpokenSentenceIsKeptWhole() {
        XCTAssertEqual(SpeechInRecording.speechOnly(SpokenAudio.question), SpokenAudio.question)
    }

    /// Speech as quiet as a built-in microphone hears it from across the desk (RMS about 0.002, the code's own
    /// "quiet speech" figure), over room noise: still speech, still sent.
    func testQuietSpeechOverRoomNoiseIsKept() throws {
        let quiet = zip(SpokenAudio.question.map { $0 * 0.02 }, SpokenAudio.roomNoise(1.3)).map { $0 + $1 }
        let kept = try XCTUnwrap(SpeechInRecording.speechOnly(quiet), "quiet speech judged as none")
        XCTAssertEqual(kept.count, quiet.count, "and kept whole")
    }

    /// A one-word dictation — "yes", "okay" — is a third of a second of voice in a press under a second long.
    func testAOneWordPressIsSpeech() throws {
        let sentence = SpokenAudio.question
        let onset = try XCTUnwrap(sentence.firstIndex { abs($0) > 0.02 })
        let word = Array(sentence[onset ..< onset + seconds(0.35)])
        let press = zip(word + [Float](repeating: 0, count: seconds(0.4)), SpokenAudio.roomNoise(0.75)).map { $0 + $1 }
        XCTAssertEqual(SpeechInRecording.speechOnly(press)?.count, press.count)
    }

    func testRoomNoiseAloneIsNoSpeech() {
        XCTAssertNil(SpeechInRecording.speechOnly(SpokenAudio.roomNoise(3)))
    }

    /// The accidental tap: under a second of room.
    func testATapOverRoomNoiseIsNoSpeech() {
        XCTAssertNil(SpeechInRecording.speechOnly(SpokenAudio.roomNoise(0.8)))
    }

    /// The key held three seconds after the last word: the recording goes whole, words and silence.
    func testASilentTailAfterSpeechGoesWhole() throws {
        let recording = SpokenAudio.question + SpokenAudio.roomNoise(3)
        XCTAssertEqual(SpeechInRecording.speechOnly(recording), recording)
    }

    /// Speech on both sides of a long pause: the whole recording, pause included, reaches the recognizer.
    func testSpeechOnBothSidesOfALongPauseGoesWhole() throws {
        let recording = SpokenAudio.question + SpokenAudio.roomNoise(4) + SpokenAudio.statement
        XCTAssertEqual(SpeechInRecording.speechOnly(recording), recording)
    }
}
