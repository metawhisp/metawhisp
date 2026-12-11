import XCTest
@testable import MetaWhisp

/// TASK-26 (SPEC, A3) — what the server refuses by the plan or its limits is told to the user in the server's own words:
/// 403 `plan_required`, 429 `ai_limit` and `meeting_limit`. They used to read "Server error: HTTP 429" after a
/// dictation and a raw JSON body in the chat; a meeting said only how many segments failed.
@MainActor
final class PlanRefusalTests: XCTestCase {
    private func body(_ code: String?, _ error: String) -> Data {
        var object: [String: Any] = ["error": error]
        if let code { object["code"] = code }
        return try! JSONSerialization.data(withJSONObject: object)
    }

    func testThePlansRefusalsAreToldInTheServersWords() {
        XCTAssertEqual(LLMRequestBody.planRefusal(status: 403, data: body("plan_required", "This needs the Full plan.")), "This needs the Full plan.")
        XCTAssertEqual(LLMRequestBody.planRefusal(status: 429, data: body("ai_limit", "Used up.")), "Used up.")
        XCTAssertEqual(LLMRequestBody.planRefusal(status: 429, data: body("meeting_limit", "Monthly limit reached.")), "Monthly limit reached.")
    }

    /// Any other failure stays what it was: a busy provider's 429, another 403, a failure of the service, no JSON.
    func testOtherFailuresAreNoRefusalOfThePlan() {
        XCTAssertNil(LLMRequestBody.planRefusal(status: 429, data: body(nil, "Too many requests")))
        XCTAssertNil(LLMRequestBody.planRefusal(status: 429, data: body("busy", "Too many requests")))
        XCTAssertNil(LLMRequestBody.planRefusal(status: 500, data: body("ai_limit", "Used up.")))
        XCTAssertNil(LLMRequestBody.planRefusal(status: 403, data: Data("nope".utf8)))
        XCTAssertNil(LLMRequestBody.planRefusal(status: 429, data: body("ai_limit", "")))
    }

    func testTheErrorsSayOnlyThoseWords() {
        XCTAssertEqual(ProcessingError.planRefused("Used up.").localizedDescription, "Used up.")
        XCTAssertEqual(TranscriptionError.planRefused("Monthly limit reached.").localizedDescription, "Monthly limit reached.")
        XCTAssertTrue(LiveEngineTranscriber.isBalanceSpent(TranscriptionError.planRefused("Monthly limit reached: …")),
                      "the live hints still stop on it")
        XCTAssertTrue(StructuredGenerator.isServiceUnavailable(ProcessingError.planRefused("Used up.")),
                      "a refusal is no failure of the conversation: it stays queued")
    }

    /// Where a refusal reaches the user: the dictation's text, the chat's two calls, the cloud transcription.
    func testTheProxyCallsTellIt() throws {
        for (path, sites) in [("Services/Processing/TextProcessor.swift", 1), ("Services/Intelligence/ChatService.swift", 2),
                              ("Services/Transcription/CloudWhisperEngine.swift", 1)] {
            let code = try OnboardingWindowTests.codeLines(of: path)
            XCTAssertEqual(code.filter { $0.contains("LLMRequestBody.planRefusal(") }.count, sites, path)
        }
    }

    /// An engine that refuses every chunk.
    private final class Refusing: TranscriptionEngine, @unchecked Sendable {
        let name = "Refusing"
        let isModelLoaded = true
        private let error: Error
        private let lock = NSLock()
        private var count = 0
        var calls: Int { lock.withLock { count } }
        init(_ error: Error) { self.error = error }
        func loadModel(_ modelName: String, progressHandler: (@Sendable (Double) -> Void)?) async throws {}
        func unloadModel() async {}
        func transcribe(audioSamples: [Float], language: String?, promptWords: [String], countUsage: Bool) async throws -> TranscriptionResult {
            lock.withLock { count += 1 }
            throw error
        }
    }

    /// A meeting's chunks refused by the plan: asked once each (a retry asks the same question), their audio kept, and
    /// the words given back for the user.
    func testARefusedMeetingIsAskedOnceKeptAndExplained() async {
        let engine = Refusing(TranscriptionError.planRefused("Monthly limit reached."))
        var told: [String] = []
        var kept = 0
        let result = await AppDelegate.transcribeStreamChunked(
            samples: [Float](repeating: 0.1, count: 16_000 * 250), engine: { engine }, speaker: .me, countUsage: false,
            refused: { told.append($0) }, saveRecovery: { _ in kept += 1; return URL(fileURLWithPath: "/tmp/kept.wav") })
        XCTAssertEqual(result.failedChunks, 2)
        XCTAssertEqual(engine.calls, 2)
        XCTAssertEqual(kept, 2)
        XCTAssertEqual(told, ["Monthly limit reached.", "Monthly limit reached."])
    }

    /// Any other failure is still tried again, and tells no plan's words.
    func testAnotherFailureIsTriedAgain() async {
        let engine = Refusing(TranscriptionError.transcriptionFailed("HTTP 500"))
        var told: [String] = []
        _ = await AppDelegate.transcribeStreamChunked(
            samples: [Float](repeating: 0.1, count: 16_000 * 20), engine: { engine }, speaker: .me, countUsage: false,
            refused: { told.append($0) }, saveRecovery: { _ in nil })
        XCTAssertEqual(engine.calls, 2)
        XCTAssertEqual(told, [])
    }

    func testAMeetingRefusedSaysWhyAndThatItIsKept() {
        XCTAssertEqual(AppDelegate.meetingRefusedLine("Monthly limit reached.", keptAll: true), "Monthly limit reached. The recording is kept in the Recovery folder.")
        XCTAssertEqual(AppDelegate.meetingRefusedLine("Monthly limit reached.", keptAll: false), "Monthly limit reached.")
    }
}
