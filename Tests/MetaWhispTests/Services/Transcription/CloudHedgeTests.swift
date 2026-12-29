import XCTest
@testable import MetaWhisp

/// TASK-74 — on a lossy network one connection to the server can stall for tens of seconds while a new one goes
/// through at once (2026-12-16: the same 277 KB upload took 0.5 s, 12 s, then failed at 24 s, back to back; the
/// server itself answered a 19.1 s dictation in 1.5 s). A dictation that has no answer after a short wait is sent
/// again on a new connection, and the first answer wins.
final class CloudHedgeTests: XCTestCase {

    /// Records which tries were started and which were cancelled.
    private actor Log {
        var started: [Int] = []
        var cancelled: [Int] = []
        func start(_ i: Int) { started.append(i) }
        func cancel(_ i: Int) { cancelled.append(i) }
    }

    /// Waits until cancelled, then says so.
    private static func hang(_ i: Int, _ log: Log) async throws -> String {
        do { try await Task.sleep(for: .seconds(30)) } catch { await log.cancel(i); throw error }
        return "late \(i)"
    }

    func testAFastAnswerSendsOneTry() async throws {
        let log = Log()
        let got = try await CloudWhisperEngine.firstAnswer(delays: [0, 0.3, 0.6]) { i in
            await log.start(i); return "answer \(i)"
        }
        XCTAssertEqual(got.value, "answer 0")
        XCTAssertEqual(got.attempt, 0)
        try await Task.sleep(for: .milliseconds(800))
        let started = await log.started
        XCTAssertEqual(started, [0], "a try that answered in time must not be sent again")
    }

    func testAStuckTryIsOvertakenByTheNextOnItsSchedule() async throws {
        let log = Log()
        let clock = ContinuousClock(), t0 = clock.now
        let got = try await CloudWhisperEngine.firstAnswer(delays: [0, 0.5, 5]) { i in
            await log.start(i)
            if i == 0 { return try await Self.hang(i, log) }
            return "answer \(i)"
        }
        let elapsed = clock.now - t0
        XCTAssertEqual(got.value, "answer 1")
        XCTAssertEqual(got.attempt, 1)
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(490), "the second try waits for its own turn")
        XCTAssertLessThan(elapsed, .seconds(2))
        try await Task.sleep(for: .milliseconds(100))
        let cancelled = await log.cancelled, started = await log.started
        XCTAssertEqual(cancelled, [0], "the stuck try is cancelled once another answers")
        XCTAssertEqual(started, [0, 1], "no third try once one answered")
    }

    func testAFailedTryStartsTheNextAtOnce() async throws {
        let clock = ContinuousClock(), t0 = clock.now
        let got = try await CloudWhisperEngine.firstAnswer(delays: [0, 5, 10]) { i in
            if i == 0 { throw URLError(.networkConnectionLost) }
            return "answer \(i)"
        }
        XCTAssertEqual(got.attempt, 1)
        XCTAssertLessThan(clock.now - t0, .seconds(1), "a failure does not wait out the schedule")
    }

    func testEveryTryFailingThrowsTheFirstFailure() async {
        let log = Log()
        do {
            _ = try await CloudWhisperEngine.firstAnswer(delays: [0, 0.1, 0.2]) { i -> String in
                await log.start(i)
                throw URLError(i == 0 ? .timedOut : .networkConnectionLost)
            }
            XCTFail("all tries failed, so the call must throw")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        let started = await log.started
        XCTAssertEqual(started.sorted(), [0, 1, 2], "the ceiling is the schedule's length")
    }

    func testOfflineFailsAtOnceWithoutFurtherTries() async {
        let log = Log()
        let clock = ContinuousClock(), t0 = clock.now
        do {
            _ = try await CloudWhisperEngine.firstAnswer(delays: [0, 5, 10]) { i -> String in
                await log.start(i)
                throw URLError(.notConnectedToInternet)
            }
            XCTFail("offline must throw")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
        }
        XCTAssertLessThan(clock.now - t0, .seconds(2), "offline goes to Recovery at once, not after the schedule")
        try? await Task.sleep(for: .milliseconds(600))
        let started = await log.started
        XCTAssertEqual(started, [0], "no try is sent after the Mac is found offline")
    }

    func testADictationIsSentAtMostThreeTimesOnAScheduleThatGrowsWithItsLength() {
        XCTAssertEqual(CloudWhisperEngine.hedgeDelays(forAudioSeconds: 10, countUsage: true), [0, 4, 8])
        XCTAssertEqual(CloudWhisperEngine.hedgeDelays(forAudioSeconds: 60, countUsage: true), [0, 9, 18])
        XCTAssertEqual(CloudWhisperEngine.hedgeDelays(forAudioSeconds: 0, countUsage: true), [0, 3, 6])
        XCTAssertEqual(CloudWhisperEngine.hedgeDelays(forAudioSeconds: .nan, countUsage: true), [0, 3, 6])
        XCTAssertEqual(CloudWhisperEngine.hedgeDelays(forAudioSeconds: .infinity, countUsage: true).count, 3)
    }

    func testAMeetingChunkIsSentOnce() {
        XCTAssertEqual(CloudWhisperEngine.hedgeDelays(forAudioSeconds: 120, countUsage: false), [0])
    }

    // MARK: - A repeat only ever helps by bringing text (Codex P1, 2026-12-17)

    /// The server counts each request that reaches it, so while the first try holds a dictation's seconds a repeat
    /// can be refused for the quota (429) although the first would succeed. That refusal is not the dictation's answer.
    func testARepeatThatBringsNoTextDoesNotEndTheDictation() async throws {
        let got = try await CloudWhisperEngine.firstAnswer(delays: [0, 0.05, 0.1], isAnswer: { $0 != "refused" }) { i in
            if i == 0 { try await Task.sleep(for: .milliseconds(300)); return "text" }
            return "refused"
        }
        XCTAssertEqual(got.value, "text")
        XCTAssertEqual(got.attempt, 0, "the first try's text wins over the repeats' refusals")
    }

    /// Codex, 2026-12-17: arrival order is not try order. The first try can stall on its way up while a repeat
    /// reaches the server first and holds the seconds; the first try is then refused, and the repeat brings the text.
    func testAFirstTrysRefusalWaitsForTheRepeats() async throws {
        let got = try await CloudWhisperEngine.firstAnswer(delays: [0, 5, 10], isAnswer: { $0 != "refused" }) { i in
            if i == 0 { return "refused" }
            try await Task.sleep(for: .milliseconds(100)); return "text"
        }
        XCTAssertEqual(got.value, "text")
        XCTAssertEqual(got.attempt, 1)
    }

    /// Every try refused: none of them holds anything, so the refusal is real and stands, quickly.
    func testWhenEveryTryIsRefusedTheRefusalStands() async throws {
        let log = Log()
        let clock = ContinuousClock(), t0 = clock.now
        let got = try await CloudWhisperEngine.firstAnswer(delays: [0, 5, 10], isAnswer: { $0 != "refused" }) { i in
            await log.start(i); return "refused"
        }
        XCTAssertEqual(got.value, "refused")
        XCTAssertEqual(got.attempt, 0)
        XCTAssertLessThan(clock.now - t0, .seconds(2), "a refusal does not wait out the schedule")
        let started = await log.started
        XCTAssertEqual(started, [0, 1, 2])
    }

    /// A refusal beside a failure is not a real refusal: the dictation ends as a failure, never as a pause.
    func testARefusalBesideAFailureEndsAsTheFailure() async {
        do {
            _ = try await CloudWhisperEngine.firstAnswer(delays: [0, 5, 10], isAnswer: { $0 != "refused" }) { i -> String in
                if i == 1 { throw URLError(.networkConnectionLost) }
                return "refused"
            }
            XCTFail("a try failed and none brought text, so the call must throw")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .networkConnectionLost)
        }
    }

    /// When nothing brings text, the dictation ends as it would have without repeats: with the first try's failure.
    func testWhenNothingAnswersTheFirstTrysOwnFailureIsThrown() async {
        do {
            _ = try await CloudWhisperEngine.firstAnswer(delays: [0, 0.05, 0.1], isAnswer: { $0 != "refused" }) { i -> String in
                if i == 0 { try await Task.sleep(for: .milliseconds(200)); throw URLError(.timedOut) }
                if i == 1 { throw URLError(.networkConnectionLost) }
                return "refused"
            }
            XCTFail("no try brought text, so the call must throw")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut, "the first try's failure, not a repeat's")
        }
    }

    // MARK: - Schedule and cancellation

    /// A try that fails starts the next at once; the one after still waits for its own time.
    func testAnEarlyFailureDoesNotPullTheThirdTryForward() async throws {
        let log = Log()
        let clock = ContinuousClock(), t0 = clock.now
        let got = try await CloudWhisperEngine.firstAnswer(delays: [0, 0.3, 0.6]) { i in
            await log.start(i)
            if i == 0 { throw URLError(.networkConnectionLost) }
            if i == 1 { return try await Self.hang(i, log) }
            return "answer \(i)"
        }
        XCTAssertEqual(got.attempt, 2)
        XCTAssertGreaterThanOrEqual(clock.now - t0, .milliseconds(590), "the third try keeps its own time")
        let started = await log.started
        XCTAssertEqual(started, [0, 1, 2], "a stale timer launches nothing twice")
    }

    private final class Marked: Error {}

    /// A meeting chunk has one try: its failure reaches the caller as it was thrown.
    func testASingleTryPassesItsFailureThroughUnchanged() async {
        let thrown = Marked()
        do {
            _ = try await CloudWhisperEngine.firstAnswer(delays: [0]) { _ -> String in throw thrown }
            XCTFail("the only try failed")
        } catch {
            XCTAssertTrue((error as? Marked) === thrown)
        }
    }

    func testCancellingTheDictationCancelsEveryTry() async throws {
        let log = Log()
        let task = Task { try await CloudWhisperEngine.firstAnswer(delays: [0, 0.05, 0.1]) { i in
            await log.start(i); return try await Self.hang(i, log)
        } }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        do { _ = try await task.value; XCTFail("a cancelled dictation must not answer") } catch {}
        try await Task.sleep(for: .milliseconds(100))
        let cancelled = await log.cancelled
        XCTAssertEqual(cancelled.sorted(), [0, 1, 2])
    }

    // MARK: - Only the quota refusal waits for the others (Codex, 2026-12-17, second re-review)

    private static func http(_ status: Int, _ body: String) -> (Data, URLResponse) {
        let url = URL(string: "https://api.metawhisp.com/api/pro/transcribe")!
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
    private static let quotaRefusal = #"{"error":"used up","code":"dictation_limit","reset_at_ms":1798761600000}"#

    func testTextAndTheQuotaRefusalComeBackAsTheyAre() throws {
        XCTAssertEqual((try CloudWhisperEngine.textOrQuotaRefusal(Self.http(200, #"{"text":"hi"}"#)).1 as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual((try CloudWhisperEngine.textOrQuotaRefusal(Self.http(429, Self.quotaRefusal)).1 as? HTTPURLResponse)?.statusCode, 429)
    }

    func testAnyOtherRefusalIsThisTrysFailure() {
        XCTAssertThrowsError(try CloudWhisperEngine.textOrQuotaRefusal(Self.http(502, #"{"error":"Transcription failed"}"#))) { error in
            guard case TranscriptionError.transcriptionFailed(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(reason, "Transcription failed", "the same error the dictation got before repeats")
        }
        XCTAssertThrowsError(try CloudWhisperEngine.textOrQuotaRefusal(Self.http(429, #"{"error":"x","code":"meeting_limit"}"#)))
    }

    /// The case Codex found: a repeat reaches the server first and holds the seconds, so the other two are refused
    /// for the quota; then the repeat's Groq calls fail and the server answers 502. The quota refusals were caused by
    /// that repeat, so the dictation ends as a failure (Recovery keeps the audio), never as a pause.
    func testAQuotaRefusalBesideAServerFailureIsNotAPause() async {
        do {
            _ = try await CloudWhisperEngine.firstAnswer(
                delays: [0, 0.05, 0.1], isAnswer: { ($0.1 as? HTTPURLResponse)?.statusCode == 200 }
            ) { i in
                if i == 1 {
                    try await Task.sleep(for: .milliseconds(150))
                    return try CloudWhisperEngine.textOrQuotaRefusal(Self.http(502, #"{"error":"Transcription failed"}"#))
                }
                return try CloudWhisperEngine.textOrQuotaRefusal(Self.http(429, Self.quotaRefusal))
            }
            XCTFail("a quota refusal beside a server failure must not be the dictation's outcome")
        } catch {
            guard case TranscriptionError.transcriptionFailed = error else { return XCTFail("\(error)") }
        }
    }
}
