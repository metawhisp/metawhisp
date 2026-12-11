import XCTest
@testable import MetaWhisp

/// TASK-26 × TASK-30 — on the $5 plan the screen opens with a key for the chosen text provider, whichever of the
/// seven it is, on the main actor and off it alike (owner, 2026-12-03: only a key that works). A key of a provider
/// that is not chosen opens nothing: no text is sent with it.
@MainActor
final class ScreenAndCallsOwnProvidersTests: XCTestCase {
    private var savedKeys: [LLMProvider: String] = [:]
    private var saved: (plan: String?, isPro: Bool, cloud: Bool, screen: Bool, provider: String)!

    override func setUp() {
        let license = LicenseService.shared, settings = AppSettings.shared
        saved = (license.plan, license.isPro, license.hasCloudDictation, settings.screenContextEnabled,
                 settings.llmProvider)
        for provider in LLMProvider.allCases {
            savedKeys[provider] = settings.apiKey(for: provider)
            settings.setAPIKey("", for: provider)
        }
        settings.screenContextEnabled = true
        license.plan = "transcription"
        license.isPro = false
        license.hasCloudDictation = true
    }

    override func tearDown() {
        let license = LicenseService.shared, settings = AppSettings.shared
        for (provider, key) in savedKeys { settings.setAPIKey(key, for: provider) }
        settings.llmProvider = saved.provider
        settings.screenContextEnabled = saved.screen
        license.plan = saved.plan
        license.isPro = saved.isPro
        license.hasCloudDictation = saved.cloud
    }

    func testEachChosenProvidersKeyOpensTheScreen() async {
        let settings = AppSettings.shared
        for provider in LLMProvider.allCases {
            settings.llmProvider = provider.rawValue
            XCTAssertFalse(settings.screenContextOn, "\(provider) without a key")
            let closed = await Task.detached { ScreenAndCalls.screenIsOpenNow }.value
            XCTAssertFalse(closed, "\(provider) without a key, off the main actor")
            settings.setAPIKey("test-key-\(provider.rawValue)", for: provider)
            XCTAssertTrue(settings.screenContextOn, "\(provider)")
            let open = await Task.detached { ScreenAndCalls.screenIsOpenNow }.value
            XCTAssertTrue(open, "\(provider), off the main actor")
            settings.setAPIKey("", for: provider)
        }
    }

    func testAnotherProvidersKeyOpensNothing() {
        let settings = AppSettings.shared
        for chosen in LLMProvider.allCases {
            settings.llmProvider = chosen.rawValue
            for other in LLMProvider.allCases where other != chosen { settings.setAPIKey("test-key", for: other) }
            XCTAssertFalse(settings.screenContextOn, "\(chosen) chosen, every other provider keyed")
            XCTAssertFalse(ScreenAndCalls.screenIsOpenNow, "\(chosen) chosen, off the main actor")
            for other in LLMProvider.allCases { settings.setAPIKey("", for: other) }
        }
    }

    /// The merge's own trap: Claude chosen, only an OpenAI key — no text is sent with it, so the screen stays closed.
    func testClaudeChosenWithOnlyAnOpenAIKeyStaysClosed() async {
        let settings = AppSettings.shared
        settings.setAPIKey("test-key", for: .openai)
        settings.llmProvider = LLMProvider.anthropic.rawValue
        XCTAssertFalse(settings.screenContextOn)
        let closed = await Task.detached { ScreenAndCalls.screenIsOpenNow }.value
        XCTAssertFalse(closed, "off the main actor")
        settings.llmProvider = LLMProvider.openai.rawValue
        XCTAssertTrue(settings.screenContextOn)
        let open = await Task.detached { ScreenAndCalls.screenIsOpenNow }.value
        XCTAssertTrue(open, "OpenAI chosen, off the main actor")
    }

    /// A stored provider the app does not know is OpenAI, off the main actor as on it.
    func testAnUnknownStoredProviderIsOpenAIOffTheMainActorToo() {
        let settings = AppSettings.shared
        settings.llmProvider = "retired-provider"
        settings.setAPIKey("test-key", for: .openai)
        XCTAssertTrue(settings.screenContextOn)
        XCTAssertTrue(ScreenAndCalls.screenIsOpenNow)
    }
}
