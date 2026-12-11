import XCTest
@testable import MetaWhisp

/// TASK-26 (SPEC: "Meeting chunks (final and live) carry meeting_id, start, end") — every piece of a meeting's audio
/// the Pro proxy transcribes names its meeting and where it sits on the meeting's timeline, in seconds from the
/// recording's start. The server counts a meeting by its furthest end, once: both channels, the live passes, the final
/// pass and its retries together. A dictation never names a meeting.
@MainActor
final class MeetingSpanTests: XCTestCase {
    private let meeting = UUID(uuidString: "7B2F9A1C-0000-4000-8000-000000000001")!

    // MARK: - What the proxy is sent

    func testTheProxyIsToldTheMeetingAndTheSpan() throws {
        let url = CloudWhisperEngine.proxyTranscribeURLString(language: nil, promptWords: [], countUsage: false,
                                                              span: MeetingSpan(meeting: meeting, start: 150.5, end: 250))
        let items = try XCTUnwrap(URLComponents(string: url)?.queryItems)
        XCTAssertEqual(items.first { $0.name == "meeting_id" }?.value, "7b2f9a1c-0000-4000-8000-000000000001")
        XCTAssertEqual(items.first { $0.name == "start" }?.value, "150.5")
        XCTAssertEqual(items.first { $0.name == "end" }?.value, "250")
        XCTAssertEqual(items.first { $0.name == "count_usage" }?.value, "false")
    }

    /// The proxy's own path: the URL is built inside the call that carries the span, with no span handed to it.
    func testTheProxyURLReadsTheCallsSpan() {
        let span = MeetingSpan(meeting: meeting, start: 1, end: 2)
        let url = MeetingSpan.$current.withValue(span) {
            CloudWhisperEngine.proxyTranscribeURLString(language: nil, promptWords: [], countUsage: false)
        }
        XCTAssertTrue(url.contains("meeting_id=7b2f9a1c-0000-4000-8000-000000000001"), url)
        let dictation = MeetingSpan.$current.withValue(span) {
            CloudWhisperEngine.proxyTranscribeURLString(language: nil, promptWords: [], countUsage: true)
        }
        XCTAssertFalse(dictation.contains("meeting_id"), "a dictation inside a meeting's call still names none")
    }

    /// Codex span review, P1 — the server takes spans up to a day; a recording past it is named as a run of half-day
    /// meetings, each span inside its own, so no chunk of a long recording is refused. The first half day keeps the
    /// recording's own id; later ones get ids of their own, the same every time.
    func testALongRecordingIsNamedInHalfDays() throws {
        let day = 86_400
        let late = try XCTUnwrap(MeetingSpan.of(meeting: meeting, from: (day - 50) * 16_000, to: (day + 100) * 16_000))
        XCTAssertEqual(late.start, Double(day / 2 - 50), accuracy: 0.001)
        XCTAssertEqual(late.end, Double(day / 2 + 100), accuracy: 0.001)
        XCTAssertNotEqual(late.meeting, meeting)
        XCTAssertEqual(MeetingSpan.of(meeting: meeting, from: (day - 10) * 16_000, to: day * 16_000)?.meeting, late.meeting,
                       "the same half day, the same id")
        XCTAssertEqual(MeetingSpan.of(meeting: meeting, from: 0, to: 16_000)?.meeting, meeting)
        let span = try XCTUnwrap(MeetingSpan.of(meeting: meeting, from: (3 * day + 7) * 16_000, to: (3 * day + 9) * 16_000))
        XCTAssertLessThan(span.end, Double(day))
    }

    /// Codex span review 2, P1 — a final-pass chunk never reaches across a half day's end: it is cut there, so the
    /// part before is not counted past its end and again by the part after. Nothing is dropped.
    func testFinalChunksAreCutWhereAHalfDayEnds() {
        let chunks: [[Float]] = [[Float](repeating: 1, count: 8), [Float](repeating: 2, count: 8), [Float](repeating: 3, count: 8)]
        let cut = MeetingSpan.cutAtParts(chunks, partSamples: 10, minPieceSamples: 1)
        XCTAssertEqual(cut.map(\.count), [8, 2, 6, 4, 4])
        XCTAssertEqual(cut.flatMap { $0 }, chunks.flatMap { $0 }, "every sample, in order")
        XCTAssertEqual(MeetingSpan.cutAtParts(chunks, partSamples: 100).map(\.count), [8, 8, 8], "a short meeting is not cut")
    }

    /// Codex span review 3, P1 — a cut that would leave a piece shorter than the final pass transcribes is not made:
    /// the chunk stays whole (its few samples past the end may count twice), never a fragment the pass skips.
    func testACutNeverLeavesAPieceTooShortToTranscribe() {
        let chunks: [[Float]] = [[Float](repeating: 1, count: 8), [Float](repeating: 2, count: 8), [Float](repeating: 3, count: 8)]
        let cut = MeetingSpan.cutAtParts(chunks, partSamples: 10, minPieceSamples: 3)
        XCTAssertEqual(cut.map(\.count), [10, 6, 4, 4], "2 samples before the first end join the piece before; each ends at an end")
        XCTAssertEqual(cut.flatMap { $0 }, chunks.flatMap { $0 })
        let after = MeetingSpan.cutAtParts(chunks, partSamples: 15, minPieceSamples: 3)
        XCTAssertEqual(after.map(\.count), [8, 7, 9], "1 sample after the end joins the piece after it")
        let last = MeetingSpan.cutAtParts(Array(chunks.prefix(2)), partSamples: 15, minPieceSamples: 3)
        XCTAssertEqual(last.map(\.count), [8, 8], "the recording ends within it: it goes back across the end, never alone")
        XCTAssertGreaterThanOrEqual(MeetingSpan.minPieceSamples, 16_000, "at least a second: the pass skips under half one")
    }

    /// Codex span review 2, P1 — the other side's live call names a span only inside the audio this capture has fed
    /// since its last restart: a call queued before a restart, read against the new base, would claim time the
    /// meeting has not reached.
    func testALiveSpanOutsideThisCapturesAudioNamesNone() {
        let stale = LiveSampleRange(from: 590 * 16_000, to: 592 * 16_000)
        XCTAssertNil(LiveHintsMeeting.liveSpan(meeting: meeting, stream: .them, range: stale, systemBase: 599 * 16_000, systemFed: 16_000))
        let fresh = LiveSampleRange(from: 0, to: 16_000)
        XCTAssertEqual(LiveHintsMeeting.liveSpan(meeting: meeting, stream: .them, range: fresh, systemBase: 599 * 16_000, systemFed: 16_000),
                       MeetingSpan.of(meeting: meeting, from: 599 * 16_000, to: 600 * 16_000))
        XCTAssertEqual(LiveHintsMeeting.liveSpan(meeting: meeting, stream: .me, range: stale, systemBase: 599 * 16_000, systemFed: 0),
                       MeetingSpan.of(meeting: meeting, from: 590 * 16_000, to: 592 * 16_000), "the user's side is never rebased")
    }

    func testADictationNeverNamesAMeeting() {
        let span = MeetingSpan(meeting: meeting, start: 0, end: 10)
        XCTAssertFalse(CloudWhisperEngine.proxyTranscribeURLString(language: nil, promptWords: [], countUsage: true, span: span)
            .contains("meeting_id"))
        XCTAssertFalse(CloudWhisperEngine.proxyTranscribeURLString(language: nil, promptWords: [], countUsage: false, span: nil)
            .contains("meeting_id"))
    }

    func testASpanFromSamplesOnTheMeetingsTimeline() {
        XCTAssertEqual(MeetingSpan.of(meeting: meeting, from: 16_000, to: 48_000), MeetingSpan(meeting: meeting, start: 1, end: 3))
        XCTAssertNil(MeetingSpan.of(meeting: nil, from: 0, to: 16_000), "no meeting known")
        XCTAssertNil(MeetingSpan.of(meeting: meeting, from: 16_000, to: 16_000), "no audio")
    }

    // MARK: - The final pass

    /// A 250 s channel goes in two chunks; each names the meeting and its own place, and its audio fits in its span.
    func testEachChunkOfTheFinalPassNamesItsPlace() async {
        let engine = FakeLiveEngine()
        let channel = [Float](repeating: 0.1, count: 16_000 * 250)
        _ = await AppDelegate.transcribeStreamChunked(samples: channel, engine: { engine }, speaker: .me, countUsage: false,
                                                      meeting: meeting, saveRecovery: { _ in nil })
        let spans = engine.calls.compactMap(\.span)
        XCTAssertEqual(spans.count, engine.calls.count, "every chunk names its place")
        guard spans.count == 2 else { return XCTFail("two chunks, each with its span: \(spans)") }
        XCTAssertEqual(spans.map(\.meeting), [meeting, meeting])
        XCTAssertEqual(spans.first?.start, 0)
        XCTAssertEqual(spans.last?.end ?? 0, 250, accuracy: 0.001)
        XCTAssertEqual(spans[0].end, spans[1].start, accuracy: 0.001)
        for (call, span) in zip(engine.calls, spans) {
            XCTAssertLessThanOrEqual(Double(call.sampleCount) / 16_000, span.end - span.start + 0.001)
        }
    }

    // MARK: - The live passes

    /// The other side's utterance names the span the session gives for its range.
    func testALiveUtteranceNamesItsPlace() async throws {
        let engine = FakeLiveEngine()
        let given = MeetingSpan(meeting: meeting, start: 61, end: 63)
        let transcriber = LiveEngineTranscriber(engineProvider: { engine }, languageProvider: { "en" },
                                                promptWordsProvider: { _ in [] }, generationProvider: { 1 },
                                                span: { stream, range in
                                                    stream == .them && range == LiveSampleRange(from: 16_000, to: 48_000) ? given : nil
                                                })
        _ = try await transcriber.transcribe(samples: [Float](repeating: 0.1, count: 32_000),
                                             range: LiveSampleRange(from: 16_000, to: 48_000), countUsage: false)
        XCTAssertEqual(engine.calls.map(\.span), [given])
    }

    /// The user's own batch names a span from its first utterance's start that holds all of the batch's audio, the
    /// short silences between its utterances too.
    func testTheUsersBatchNamesASpanThatHoldsItsAudio() {
        let first = MeBatcher.Utterance(startSample: 16_000, endSample: 32_000)
        let last = MeBatcher.Utterance(startSample: 32_000, endSample: 48_000)
        let range = MeBatcher.range(of: [first, last], audioSamples: 40_000)
        XCTAssertEqual(range, LiveSampleRange(from: 16_000, to: 56_000), "the audio is longer than the speech: it fits")
        XCTAssertEqual(MeBatcher.range(of: [first, MeBatcher.Utterance(startSample: 160_000, endSample: 176_000)], audioSamples: 40_000),
                       LiveSampleRange(from: 16_000, to: 176_000), "far apart: the speech's own span")
    }
}
