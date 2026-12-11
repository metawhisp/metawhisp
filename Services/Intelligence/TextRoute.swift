import Foundation

/// Where text that needs a model goes, decided in one place for every feature that sends it (TASK-30).
///
/// Owner, 2026-12-02: text goes where the user chose. A Pro user's text goes to the MetaWhisp server unless they
/// picked their own provider in Settings; a picked provider is used only with its key and never stands in for
/// another, nor falls back to Pro; the model on this Mac is used only when no cloud route is set up. Before, the
/// local model came first, so a Pro user who turned it on lost the server to a 6,000-character model.
///
/// The prompt is sized for the route it is sent to (ITER-081): it is chosen once per attempt.
enum TextRoute: Equatable {
    case pro(licenseKey: String)
    case ownKey(OwnKeySetup)
    case local
    case none

    enum Kind: String {
        case pro
        case ownKey = "own-key"
        case local
        case none
    }

    /// The rule, on what each route can do now.
    static func kind(proAvailable: Bool, prefersPro: Bool, ownKeyAvailable: Bool, localAvailable: Bool) -> Kind {
        if proAvailable && prefersPro { return .pro }
        if ownKeyAvailable { return .ownKey }
        if localAvailable { return .local }
        return .none
    }

    /// The rule, with what each route needs. Pro needs the license key this Mac holds; the user's own provider needs
    /// its key (`ownKey` is nil without one); the local model needs to be loaded.
    static func decide(isPro: Bool, licenseKey: String?, prefersPro: Bool, ownKey: OwnKeySetup?,
                       localReady: Bool) -> TextRoute {
        switch kind(proAvailable: isPro && licenseKey != nil, prefersPro: prefersPro,
                    ownKeyAvailable: ownKey != nil, localAvailable: localReady) {
        case .pro: return .pro(licenseKey: licenseKey ?? "")
        case .ownKey: return ownKey.map { .ownKey($0) } ?? .none
        case .local: return .local
        case .none: return .none
        }
    }

    /// The route now. `localAllowed` is false for work that must not run on this Mac's model (the backfills: a
    /// pass of many prompts through it froze a Mac, 2026-05-13).
    @MainActor
    static func current(localAllowed: Bool = true) -> TextRoute {
        let license = LicenseService.shared
        let settings = AppSettings.shared
        return decide(isPro: license.isPro, licenseKey: license.licenseKey, prefersPro: settings.textUsesPro,
                      ownKey: settings.ownKeySetup, localReady: localAllowed && LocalLLMService.shared.isReady)
    }

    var kind: Kind {
        switch self {
        case .pro: .pro
        case .ownKey: .ownKey
        case .local: .local
        case .none: .none
        }
    }

    var isCloud: Bool { kind == .pro || kind == .ownKey }

    /// For the log: never a key.
    var name: String {
        switch self {
        case .pro: "pro"
        case .ownKey(let setup): "own-key \(setup)"
        case .local: "local"
        case .none: "none"
        }
    }

    /// The prompt's ceiling. Cloud routes, in UTF-16 units: Pro takes the
    /// whole meeting — the proxy accepts 128,000 units from the two
    /// extractors — and a user's own key keeps 20,000, its provider's
    /// limits not being ours to know. The local route keeps its own budget of
    /// 6,000, counted in Characters as `LocalLLMService` counts it; it is not
    /// a UTF-16 ceiling. No route has no prompt.
    var unitLimit: Int {
        switch self {
        case .local: 6_000
        case .pro: LLMRequestBody.extractionMaxPromptChars
        case .ownKey: 20_000
        case .none: 0
        }
    }

    /// The request both extractors send to `POST /api/pro/advice`. A whole
    /// meeting is a larger prompt than the 30 s the proxy used to be given:
    /// the proxy's provider chain is asked to finish within 55 s, and the app
    /// waits 60.
    static func proAdviceRequest(system: String, user: String, licenseKey: String,
                                 tier: LLMTier, serviceId: String) throws -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.metawhisp.com/api/pro/advice")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(licenseKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 60
        let body = LLMRequestBody.proAdviceBody(system: system, user: user, tier: tier,
                                                serviceId: serviceId, deadlineMs: 55_000)
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }
}
