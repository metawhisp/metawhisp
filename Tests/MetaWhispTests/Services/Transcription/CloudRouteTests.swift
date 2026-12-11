import XCTest
@testable import MetaWhisp

/// TASK-54 — where a cloud transcription goes, and whether that way times each phrase.
///
/// A meeting is cut differently when the answer carries no phrase times (gpt-transcribe on the user's own OpenAI
/// key), so the question must be answered by the same decision that picks the way, never by a second guess.
final class CloudRouteTests: XCTestCase {

    private let openAIKey = (provider: CloudTranscriptionProvider.openai, key: "test-openai-key")
    private let groqKey = (provider: CloudTranscriptionProvider.groq, key: "test-groq-key")
    private let noKey = (provider: CloudTranscriptionProvider.openai, key: "  ")

    private func route(_ plan: LicensePlan, license: String? = "test-license", paused: Bool = false, countUsage: Bool,
                       own: (provider: CloudTranscriptionProvider, key: String)) -> CloudRoute {
        CloudWhisperEngine.route(plan: plan, licenseKey: license, paused: paused, countUsage: countUsage, ownKey: own)
    }

    func testAMeetingOnTheFullPlanGoesThroughTheProxyAndIsTimed() {
        let way = route(.full, countUsage: false, own: openAIKey)
        XCTAssertEqual(way, .proxy(licenseKey: "test-license"))
        XCTAssertTrue(way.answersWithPhraseTimes)
    }

    func testAMeetingOnTheDictationPlanGoesToTheOwnOpenAIKeyAndIsNotTimed() {
        let way = route(.transcription, countUsage: false, own: openAIKey)
        XCTAssertEqual(way, .ownKey(provider: .openai, key: "test-openai-key"))
        XCTAssertFalse(way.answersWithPhraseTimes)
    }

    func testWithoutAPlanTheOwnGroqKeyIsTimed() {
        let way = route(.free, license: nil, countUsage: false, own: groqKey)
        XCTAssertEqual(way, .ownKey(provider: .groq, key: "test-groq-key"))
        XCTAssertTrue(way.answersWithPhraseTimes)
    }

    func testAPausedDictationLeavesTheProxyForTheOwnKey() {
        XCTAssertEqual(route(.full, paused: true, countUsage: true, own: openAIKey), .ownKey(provider: .openai, key: "test-openai-key"))
        XCTAssertEqual(route(.full, paused: true, countUsage: false, own: openAIKey), .proxy(licenseKey: "test-license"),
                       "the pause is the dictation's: a meeting is not metered")
    }

    func testABlankOwnKeyIsNoKeyAndKeepsTodaysChunks() {
        let way = route(.free, license: nil, countUsage: false, own: noKey)
        XCTAssertEqual(way, .noKey)
        XCTAssertTrue(way.answersWithPhraseTimes, "nothing is sent, so nothing about the cut changes")
    }

    /// An engine that does not say — the one on this Mac — times its phrases.
    func testAnEngineThatDoesNotSayIsTimed() async {
        final class Quiet: TranscriptionEngine, @unchecked Sendable {
            let name = "Quiet"
            let isModelLoaded = true
            func loadModel(_ modelName: String, progressHandler: (@Sendable (Double) -> Void)?) async throws {}
            func unloadModel() async {}
            func transcribe(audioSamples: [Float], language: String?, promptWords: [String], countUsage: Bool) async throws -> TranscriptionResult {
                TranscriptionResult(text: "", language: nil, duration: 0, processingTime: 0, segments: [])
            }
        }
        let quietTimed = await Quiet().answersWithPhraseTimes(countUsage: false)
        XCTAssertTrue(quietTimed)
    }
}
