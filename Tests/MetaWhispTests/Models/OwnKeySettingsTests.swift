import Security
import XCTest
@testable import MetaWhisp

/// TASK-30 — each provider's key lives in the Keychain under its own name and nowhere else; each provider keeps the
/// model the user picked for it; the setup a request needs is the chosen provider's key and model, or nothing.
@MainActor
final class OwnKeySettingsTests: XCTestCase {

    /// A keychain in memory.
    private final class MemoryKeychain: KeychainBackend {
        var items: [String: Data] = [:]
        func copy(service: String, account: String) -> (OSStatus, Data?) {
            items[account].map { (errSecSuccess, $0) } ?? (errSecItemNotFound, nil)
        }
        func add(service: String, account: String, data: Data) -> OSStatus {
            guard items[account] == nil else { return errSecDuplicateItem }
            items[account] = data
            return errSecSuccess
        }
        func update(service: String, account: String, data: Data) -> OSStatus {
            guard items[account] != nil else { return errSecItemNotFound }
            items[account] = data
            return errSecSuccess
        }
        func delete(service: String, account: String) -> OSStatus {
            items.removeValue(forKey: account) == nil ? errSecItemNotFound : errSecSuccess
        }
    }

    private var keychain: MemoryKeychain!
    private let settings = AppSettings.shared
    private var savedProvider = ""
    private var savedModels = ""
    private var savedUsesPro = true

    override func setUp() async throws {
        try await super.setUp()
        keychain = MemoryKeychain()
        KeychainHelper.backend = keychain
        savedProvider = settings.llmProvider
        savedModels = settings.llmModelsRaw
        savedUsesPro = settings.textUsesPro
    }

    override func tearDown() async throws {
        for provider in LLMProvider.allCases { settings.setAPIKey("", for: provider) }
        settings.llmProvider = savedProvider
        settings.llmModelsRaw = savedModels
        settings.textUsesPro = savedUsesPro
        KeychainHelper.backend = KeychainHelper.defaultBackend
        try await super.tearDown()
    }

    func testEachProvidersKeyIsKeptInTheKeychainUnderItsOwnName() {
        let accounts: [LLMProvider: String] = [
            .openai: "com.metawhisp.openaiKey", .anthropic: "com.metawhisp.anthropicKey",
            .gemini: "com.metawhisp.geminiKey", .groq: "com.metawhisp.groqKey",
            .cerebras: "com.metawhisp.cerebrasKey", .openrouter: "com.metawhisp.openrouterKey",
            .aimlapi: "com.metawhisp.aimlapiKey",
        ]
        for (provider, account) in accounts {
            let secret = "secret-\(provider.rawValue)-0123456789"
            settings.setAPIKey(secret, for: provider)
            XCTAssertEqual(keychain.items[account].flatMap { String(data: $0, encoding: .utf8) }, secret, "\(provider)")
            XCTAssertEqual(settings.apiKey(for: provider), secret, "\(provider)")
            let defaults = UserDefaults.standard.dictionaryRepresentation().values.map { "\($0)" }
            XCTAssertFalse(defaults.contains { $0.contains(secret) }, "\(provider)'s key reached UserDefaults")
        }
        XCTAssertEqual(Set(keychain.items.keys).count, 7, "two providers share one Keychain item")
    }

    /// The Groq and Gemini keys the app already holds for transcription and meetings are the same keys.
    func testGroqAndGeminiShareTheKeysTheAppAlreadyHolds() {
        settings.setAPIKey("groq-0123456789", for: .groq)
        settings.setAPIKey("gemini-0123456789", for: .gemini)
        XCTAssertEqual(settings.groqKey, "groq-0123456789")
        XCTAssertEqual(settings.geminiKey, "gemini-0123456789")
    }

    func testEachProviderKeepsItsOwnModel() {
        settings.llmModelsRaw = ""
        XCTAssertEqual(settings.model(for: .anthropic), "claude-haiku-5-5")
        settings.setModel("claude-opus-5-5", for: .anthropic)
        settings.setModel("google/gemini-3.1-flash-lite", for: .openrouter)
        XCTAssertEqual(settings.model(for: .anthropic), "claude-opus-5-5")
        XCTAssertEqual(settings.model(for: .openrouter), "google/gemini-3.1-flash-lite")
        XCTAssertEqual(settings.model(for: .openai), "gpt-4o-mini")
        settings.setModel("   ", for: .anthropic)
        XCTAssertEqual(settings.model(for: .anthropic), "claude-haiku-5-5", "a blank model is the default")
    }

    func testASetupIsTheChosenProvidersKeyAndModel() {
        settings.llmProvider = LLMProvider.anthropic.rawValue
        settings.setAPIKey("openai-0123456789", for: .openai)
        XCTAssertNil(settings.ownKeySetup, "another provider's key is not the chosen provider's")
        settings.setAPIKey("claude-0123456789", for: .anthropic)
        settings.setModel("claude-sonnet-5-5", for: .anthropic)
        XCTAssertEqual(settings.ownKeySetup,
                       OwnKeySetup(provider: .anthropic, key: "claude-0123456789", model: "claude-sonnet-5-5"))
        XCTAssertEqual(settings.activeAPIKey, "claude-0123456789")
    }

    /// A stored value the app does not know reads as OpenAI, the provider the app always defaulted to.
    func testAnUnknownStoredProviderReadsAsOpenAI() {
        settings.llmProvider = "something-else"
        XCTAssertEqual(settings.ownProvider, .openai)
    }
}
