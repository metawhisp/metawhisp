import Foundation

/// Whose model an errand thinks on (TASK-38; owner, 2026-12-02: on the user's own key the agent is open to everyone,
/// on MetaWhisp's server only on the $15 plan, its trial and legacy Pro). Decided once, as an errand starts.
enum AgentRoute: Equatable, Sendable {
    /// MetaWhisp's server, on a plan with everything.
    case server
    /// The provider the user connected with their own key.
    case ownKey(OwnKeySetup)

    /// The text rule (`TextRoute`, TASK-30) without the model on this Mac: the server for a plan that prefers it, else
    /// the provider the user chose, with its key. A picked provider never falls back to the server; nil is no agent.
    static func decide(isPro: Bool, prefersPro: Bool, ownKey: OwnKeySetup?) -> AgentRoute? {
        switch TextRoute.kind(proAvailable: isPro, prefersPro: prefersPro, ownKeyAvailable: ownKey != nil,
                              localAvailable: false) {
        case .pro: .server
        case .ownKey: ownKey.map(AgentRoute.ownKey)
        case .local, .none: nil
        }
    }

    /// The route now: the license, the user's choice of provider and that provider's key, read at each ask.
    @MainActor
    static func current() -> AgentRoute? {
        let settings = AppSettings.shared
        return decide(isPro: LicenseService.shared.isPro, prefersPro: settings.textUsesPro, ownKey: settings.ownKeySetup)
    }
}
