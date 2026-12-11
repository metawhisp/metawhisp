import XCTest
@testable import MetaWhisp

/// TASK-54 — what a transcription on the user's own key sends and reads.
///
/// OpenAI shuts `whisper-1` down on 2027-02-26; its file-upload replacement is `gpt-transcribe`
/// (developers.openai.com: deprecations, guides/speech-to-text, API reference "Create transcription", read
/// 2026-12-10). That model takes `languages[]` instead of `language` ("Don't send both fields"), guide words as
/// `keywords[]` (a keyword holding `<`, `>`, a carriage return or a line feed makes the API reject the whole
/// request), and answers `{ text, languages: [{ code }], usage }` — no segments.
/// Groq's request and answer must not change.
final class OwnKeyTranscriptionRequestTests: XCTestCase {

    private func names(_ fields: [CloudFormField]) -> [String] { fields.map(\.name) }

    // MARK: - OpenAI request

    func testTheOwnOpenAIKeyRequestNamesGPTTranscribeNotWhisper1() {
        let fields = CloudTranscriptionProvider.openai.formFields(language: "en", promptWords: [])
        XCTAssertEqual(fields.first, CloudFormField(name: "model", value: "gpt-transcribe"))
        XCTAssertFalse(fields.contains { $0.value == "whisper-1" })
    }

    func testTheOpenAIRequestSendsTheLanguageAsLanguagesNeverAsLanguage() {
        let fields = CloudTranscriptionProvider.openai.formFields(language: "fr", promptWords: [])
        XCTAssertTrue(fields.contains(CloudFormField(name: "languages[]", value: "fr")))
        XCTAssertFalse(names(fields).contains("language"))
    }

    func testTheOpenAIRequestWithAutomaticLanguageSendsNoLanguage() {
        for language in [nil, "auto"] as [String?] {
            let fields = CloudTranscriptionProvider.openai.formFields(language: language, promptWords: [])
            XCTAssertFalse(names(fields).contains("languages[]"), "\(String(describing: language))")
            XCTAssertFalse(names(fields).contains("language"), "\(String(describing: language))")
        }
    }

    func testTheOpenAIRequestSendsTheGlossaryAsKeywordsNotAsAPrompt() {
        let fields = CloudTranscriptionProvider.openai.formFields(language: nil, promptWords: ["Claude", "ChatGPT"])
        XCTAssertEqual(fields.filter { $0.name == "keywords[]" }.map(\.value), ["Claude", "ChatGPT"])
        XCTAssertFalse(names(fields).contains("prompt"))
    }

    func testTheOpenAIRequestLeavesOutKeywordsTheAPIWouldRefuseTheWholeRequestFor() {
        let words = ["Claude", "a<b", "a>b", "line\nbreak", "carriage\rreturn", "both\r\nends", "ChatGPT"]
        let fields = CloudTranscriptionProvider.openai.formFields(language: nil, promptWords: words)
        XCTAssertEqual(fields.filter { $0.name == "keywords[]" }.map(\.value), ["Claude", "ChatGPT"])
    }

    /// A combining mark after `<` or `>` makes one Swift `Character` that is neither, yet the API still receives the
    /// `<` or `>` itself and refuses the whole request.
    func testAKeywordHidingARefusedCharacterUnderACombiningMarkIsLeftOut() {
        let fields = CloudTranscriptionProvider.openai.formFields(language: nil,
                                                                  promptWords: ["a<\u{0301}b", "x>\u{0301}", "Claude"])
        XCTAssertEqual(fields.filter { $0.name == "keywords[]" }.map(\.value), ["Claude"])
    }

    func testAKeywordWithACombiningAccentAndNothingRefusedIsKept() {
        let fields = CloudTranscriptionProvider.openai.formFields(language: nil, promptWords: ["Cafe\u{0301}", "naïve"])
        XCTAssertEqual(fields.filter { $0.name == "keywords[]" }.map(\.value), ["Cafe\u{0301}", "naïve"])
    }

    /// The whole request, so a field nobody asked for (`timestamp_granularities[]`, `verbose_json`, a `prompt`) fails.
    func testTheOpenAIRequestIsExactlyTheseFields() {
        XCTAssertEqual(CloudTranscriptionProvider.openai.formFields(language: "en", promptWords: ["Claude", "ChatGPT"]), [
            CloudFormField(name: "model", value: "gpt-transcribe"),
            CloudFormField(name: "languages[]", value: "en"),
            CloudFormField(name: "keywords[]", value: "Claude"),
            CloudFormField(name: "keywords[]", value: "ChatGPT"),
            CloudFormField(name: "response_format", value: "json"),
        ])
    }

    func testTheOpenAIRequestWithNoGlossaryWordsSendsNoKeywordsField() {
        XCTAssertEqual(CloudTranscriptionProvider.openai.formFields(language: "auto", promptWords: []), [
            CloudFormField(name: "model", value: "gpt-transcribe"),
            CloudFormField(name: "response_format", value: "json"),
        ])
    }

    func testTheOpenAIRequestAsksForPlainJSONNotVerboseJSON() {
        let fields = CloudTranscriptionProvider.openai.formFields(language: "en", promptWords: ["Claude"])
        XCTAssertTrue(fields.contains(CloudFormField(name: "response_format", value: "json")))
        XCTAssertFalse(fields.contains { $0.value == "verbose_json" })
    }

    // MARK: - Groq request: unchanged

    func testTheGroqRequestIsTheSameAsBefore() {
        XCTAssertEqual(CloudTranscriptionProvider.groq.formFields(language: "ru", promptWords: ["Claude", "ChatGPT"]), [
            CloudFormField(name: "model", value: "whisper-large-v3-turbo"),
            CloudFormField(name: "language", value: "ru"),
            CloudFormField(name: "prompt", value: "Claude, ChatGPT"),
            CloudFormField(name: "response_format", value: "verbose_json"),
        ])
        XCTAssertEqual(CloudTranscriptionProvider.groq.formFields(language: "auto", promptWords: []), [
            CloudFormField(name: "model", value: "whisper-large-v3-turbo"),
            CloudFormField(name: "response_format", value: "verbose_json"),
        ])
    }

    // MARK: - Answers

    func testAGPTTranscribeAnswerIsReadWithItsDetectedLanguage() throws {
        let data = Data(#"{"text":" Bonjour tout le monde ","languages":[{"code":"fr"}],"usage":{"type":"tokens","input_tokens":12,"output_tokens":6,"total_tokens":18}}"#.utf8)
        let answer = try CloudTranscriptionProvider.readAnswer(data, requestedLanguage: nil)
        XCTAssertEqual(answer.text, "Bonjour tout le monde")
        XCTAssertEqual(answer.language, "fr")
        XCTAssertTrue(answer.segments.isEmpty)
    }

    func testAGPTTranscribeAnswerWithNoReliableLanguageKeepsTheRequestedOne() throws {
        let data = Data(#"{"text":"Hi","languages":[]}"#.utf8)
        XCTAssertEqual(try CloudTranscriptionProvider.readAnswer(data, requestedLanguage: "en").language, "en")
        XCTAssertNil(try CloudTranscriptionProvider.readAnswer(data, requestedLanguage: nil).language)
    }

    func testAWhisperVerboseAnswerStillKeepsItsSegmentsAndMetrics() throws {
        let data = Data(#"{"text":"one two","language":"english","segments":[{"text":" one","start":0.0,"end":1.5,"avg_logprob":-0.2,"compression_ratio":1.1,"no_speech_prob":0.01},{"text":" two","start":1.5,"end":3.0}]}"#.utf8)
        let answer = try CloudTranscriptionProvider.readAnswer(data, requestedLanguage: "en")
        XCTAssertEqual(answer.text, "one two")
        XCTAssertEqual(answer.language, "english")
        XCTAssertEqual(answer.segments.map(\.text), [" one", " two"])
        XCTAssertEqual(answer.segments.map(\.start), [0.0, 1.5])
        XCTAssertEqual(answer.segments.map(\.end), [1.5, 3.0])
        let first = try XCTUnwrap(answer.segments.first)
        XCTAssertEqual(try XCTUnwrap(first.avgLogprob), -0.2, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(first.compressionRatio), 1.1, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(first.noSpeechProb), 0.01, accuracy: 1e-6)
        XCTAssertNil(answer.segments.last?.avgLogprob)
    }

    // MARK: - Settings

    func testSettingsDescribesTheOpenAIModelThatIsActuallyUsed() {
        let subtitle = CloudTranscriptionProvider.openai.subtitle
        XCTAssertFalse(subtitle.localizedCaseInsensitiveContains("whisper"))
        XCTAssertTrue(subtitle.contains("$0.0045/min"))
    }
}
