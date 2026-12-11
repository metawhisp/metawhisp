import Foundation
import os

/// TASK-26 (owner, 2026-12-02 and 12-03) — the $5 plan has no screen reading and no meetings: the screen is not read and
/// calls are not watched, unless the user has a key of their own that works for them — the chosen text provider's for
/// both, the chosen transcription provider's for calls; a key of a provider not chosen opens nothing. The user's
/// switches are kept as they are and work again with $15 or with such a key. What acts asks what is in force
/// (`AppSettings.screenContextOn`, `meetingsOn`); only the Settings rows show the switches themselves.
enum ScreenAndCalls {
    static func screenOpen(plan: LicensePlan, textKey: Bool) -> Bool { plan != .transcription || textKey }
    static func callsOpen(plan: LicensePlan, textKey: Bool, speechKey: Bool) -> Bool {
        plan != .transcription || textKey || speechKey
    }

    @MainActor static var screenIsOpen: Bool {
        screenOpen(plan: LicenseService.shared.licensePlan, textKey: AppSettings.shared.hasTextKey)
    }
    @MainActor static var callsAreOpen: Bool {
        callsOpen(plan: LicenseService.shared.licensePlan, textKey: AppSettings.shared.hasTextKey,
                  speechKey: CloudWhisperEngine.hasCredential(settings: AppSettings.shared, proxyAvailable: false))
    }

    /// `screenIsOpen` for what reads the screen off the main actor: the plan and the providers with a key are moved
    /// at once where they are written (LicenseService, AppSettings), and the chosen provider is read where it is kept,
    /// through the rule `ownProvider` reads it by, so nothing is left open for the time of a hop. Closed until the plan
    /// is known.
    static var screenIsOpenNow: Bool {
        let provider = LLMProvider(stored: UserDefaults.standard.string(forKey: "llmProvider"))
        return now.withLock { state in
            state.plan.map { screenOpen(plan: $0, textKey: state.textKeys.contains(provider)) } ?? false
        }
    }
    private static let now = OSAllocatedUnfairLock(initialState: (plan: LicensePlan?.none, textKeys: Set<LLMProvider>()))
    static func planIs(_ plan: LicensePlan) { now.withLock { $0.plan = plan } }
    /// The text providers the user has a key for.
    static func textKeysAre(_ providers: Set<LLMProvider>) { now.withLock { $0.textKeys = providers } }

    /// What Settings says under a switch that is not in force.
    static let screenClosed = "Part of the \(PlanFacts.full.price) plan. An API key for the provider chosen in Cloud LLM turns it on too."
    static let callsClosed = "Part of the \(PlanFacts.full.price) plan. An API key for the provider chosen in Cloud LLM or for cloud transcription turns it on too."
    /// What a meeting's start says.
    static let meetingsClosed = "Meetings are part of the \(PlanFacts.full.price) plan. An API key for the provider chosen in Cloud LLM or for cloud transcription turns them on too."
}

extension AppSettings {
    /// The chosen text provider has a key of the user's own: the one every text feature is sent with.
    var hasTextKey: Bool { Self.isKey(activeAPIKey) }

    /// Screen Context as it is in force: the user's switch, and a plan (or key) that has it.
    @MainActor var screenContextOn: Bool { screenContextEnabled && ScreenAndCalls.screenIsOpen }
    /// Meetings as they are in force.
    @MainActor var meetingsOn: Bool { meetingRecordingEnabled && ScreenAndCalls.callsAreOpen }

    /// Called from each text key's setter; reads the keys through the one provider-to-key map (`apiKey(for:)`).
    func textKeysMoved() {
        ScreenAndCalls.textKeysAre(Set(LLMProvider.allCases.filter { Self.isKey(apiKey(for: $0)) }))
    }
    private static func isKey(_ key: String) -> Bool { !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// What the screen's monitor does as what is in force changes. Only the user's own switch may ask for the permission;
/// a plan or a key coming back starts it without asking.
struct ScreenSwitch {
    enum Action: Equatable { case start(ask: Bool), stop }

    private var inForce: Bool
    private var choice: Bool

    init(inForce: Bool, choice: Bool) {
        self.inForce = inForce
        self.choice = choice
    }

    mutating func step(inForce: Bool, choice: Bool) -> Action? {
        defer {
            self.inForce = inForce
            self.choice = choice
        }
        guard inForce != self.inForce else { return nil }
        return inForce ? .start(ask: choice != self.choice) : .stop
    }
}
