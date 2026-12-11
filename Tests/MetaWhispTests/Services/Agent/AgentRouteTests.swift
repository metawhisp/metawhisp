import XCTest
@testable import MetaWhisp

/// TASK-38 — owner, 2026-12-02: on the user's own key the agent is open to everyone; on MetaWhisp's server only on
/// the $15 plan, its trial and legacy Pro. The route is the text rule (TASK-30) without the model on this Mac: the
/// server for a plan that prefers it, else the user's own provider with its key, else no agent.
@MainActor
final class AgentRouteTests: XCTestCase {
    private let key = OwnKeySetup(provider: .anthropic, key: "test-key", model: "claude-haiku-5-5")

    func testTheRouteIsThePlansServerOrTheUsersOwnKey() {
        typealias Case = (isPro: Bool, prefersPro: Bool, ownKey: Bool, route: AgentRoute?)
        let cases: [Case] = [
            // Free or $5: only the user's own key opens the agent.
            (false, true, false, nil), (false, false, false, nil),
            (false, true, true, .ownKey(key)), (false, false, true, .ownKey(key)),
            // $15, its trial, legacy Pro: the server, unless the user picked their own provider.
            (true, true, false, .server), (true, true, true, .server),
            (true, false, true, .ownKey(key)),
            // A picked provider never falls back to the server: without its key there is no agent.
            (true, false, false, nil),
        ]
        for c in cases {
            XCTAssertEqual(AgentRoute.decide(isPro: c.isPro, prefersPro: c.prefersPro, ownKey: c.ownKey ? key : nil), c.route,
                           "isPro=\(c.isPro) prefersPro=\(c.prefersPro) ownKey=\(c.ownKey)")
        }
    }

    /// The app's route reads the license, the user's choice and the chosen provider's key at each ask.
    func testTheAppsRouteReadsThePlanTheChoiceAndTheKey() {
        let putBack = Self.savedState()
        defer { putBack() }
        let (license, settings) = (LicenseService.shared, AppSettings.shared)
        license.plan = nil
        license.applyPlan(active: false)
        settings.textUsesPro = true
        settings.llmProvider = LLMProvider.anthropic.rawValue
        settings.setAPIKey("", for: .anthropic)
        XCTAssertNil(AgentRoute.current(), "Free, no key")
        settings.setAPIKey("another-key", for: .openai)
        XCTAssertNil(AgentRoute.current(), "another provider's key never stands in")
        settings.setAPIKey("test-key", for: .anthropic)
        XCTAssertEqual(AgentRoute.current(), .ownKey(OwnKeySetup(provider: .anthropic, key: "test-key",
                                                                 model: settings.model(for: .anthropic))))
        license.plan = "transcription"
        license.applyPlan(active: true)
        XCTAssertEqual(AgentRoute.current()?.isOwnKey, true, "$5 with an own key")
        license.plan = "full"
        license.applyPlan(active: true)
        XCTAssertEqual(AgentRoute.current(), .server, "$15 prefers the server")
        settings.textUsesPro = false
        XCTAssertEqual(AgentRoute.current()?.isOwnKey, true, "$15, the user picked their own provider")
        settings.setAPIKey("", for: .anthropic)
        XCTAssertNil(AgentRoute.current())
    }

    /// Criterion 1: a Free user with a key for the chosen provider is offered the agent — MetaChat's offer, the try
    /// line, Settings' tab — with no plan and no hidden switch. Criterion 6: without the key, nobody outside the plan.
    func testAFreeUserWithAnOwnKeyIsOfferedTheAgent() {
        let putBack = Self.savedState()
        defer { putBack() }
        let (license, settings) = (LicenseService.shared, AppSettings.shared)
        UserDefaults.standard.removeObject(forKey: UltraFeatures.key)
        settings.browserAgentOn = true
        settings.textUsesPro = true
        settings.llmProvider = LLMProvider.openai.rawValue
        for (plan, active) in [(nil, false), ("free", true), ("transcription", true)] as [(String?, Bool)] {
            license.plan = plan
            license.applyPlan(active: active)
            settings.setAPIKey("", for: .openai)
            let named = "plan=\(plan ?? "none")"
            XCTAssertFalse(AgentService.shared.canRunErrands, "no key: \(named)")
            XCTAssertFalse(MainSettingsView.SettingsTab.shown(agent: AgentRoute.current() != nil).contains(.agent), named)
            settings.setAPIKey("test-key", for: .openai)
            XCTAssertTrue(AgentService.shared.canRunErrands, "offered: \(named)")
            XCTAssertTrue(AgentService.shared.canStartErrands, "can start: \(named)")
            XCTAssertTrue(ChatToolExecutor().canRunErrands(), "MetaChat: \(named)")
            XCTAssertTrue(ChatView.tryLines(errandCanStart: AgentService.shared.canStartErrands).contains(AgentSetup.example), named)
            XCTAssertTrue(MainSettingsView.SettingsTab.shown(agent: AgentRoute.current() != nil).contains(.agent), named)
            settings.browserAgentOn = false
            XCTAssertFalse(AgentService.shared.canRunErrands, "the user's own switch still decides: \(named)")
            settings.browserAgentOn = true
        }
    }

    /// The app's service and Settings read the route; an errand's brain and engine are picked by it.
    func testTheAppReadsTheRouteInItsOwnPlaces() throws {
        func source(_ path: String) throws -> String {
            try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../../../" + path).standardized, encoding: .utf8)
        }
        let service = try source("Services/Agent/Service/AgentService.swift")
        XCTAssertTrue(service.contains("makeRunner: AgentRun.thinking(route: { AgentRoute.current() })"))
        XCTAssertTrue(service.contains("isPro: { AgentRoute.current() != nil }"))
        XCTAssertTrue(service.contains("settings: .app.gated(by: { AgentRoute.current() != nil })"))
        let settings = try source("Views/Windows/MainSettingsView.swift")
        XCTAssertTrue(settings.contains("ForEach(SettingsTab.shown(agent: agentIsOpen))"))
        XCTAssertTrue(settings.contains("AgentRoute.decide(isPro: license.isPro, prefersPro: settings.textUsesPro, ownKey: settings.ownKeySetup)"))
    }

    func testAnErrandsBrainAndEngineAreTheRoutes() {
        let own = AgentRun.minds(for: .ownKey(key))
        XCTAssertEqual((own.brain as? OwnKeyBrain)?.setup, key)
        XCTAssertTrue((own.engine as? OwnKeyDecisionEngine)?.brain === own.brain, "the risk is asked of the same model")
        for route in [AgentRoute.server, nil] {
            let ours = AgentRun.minds(for: route)
            XCTAssertTrue(ours.brain is ServerBrain)
            XCTAssertTrue(ours.engine is JevDecisionEngine)
        }
    }

    /// The pin for every user who changed nothing: on a plan with everything, with Settings as they come (text on
    /// MetaWhisp's server), the errand thinks on the server's brain on the product's arm and its presses are rated by
    /// the agent's service — with or without keys of their own in the Keychain, for $15, its trial and legacy Pro.
    func testAPlanUserWhoChangedNothingStaysOnTheServer() {
        let putBack = Self.savedState()
        defer { putBack() }
        let (license, settings) = (LicenseService.shared, AppSettings.shared)
        settings.textUsesPro = true   // the default of `@AppStorage("textUsesPro")`
        for (plan, trial) in [("full", false), ("full", true), ("pro", false), ("legacy", false)] {
            license.plan = plan
            license.applyPlan(active: true)
            license.isTrial = trial
            for key in ["", "a-key-of-their-own"] {
                for provider in LLMProvider.allCases { settings.setAPIKey(key, for: provider) }
                let named = "plan=\(plan) trial=\(trial) key=\(!key.isEmpty)"
                XCTAssertEqual(AgentRoute.current(), .server, named)
                let minds = AgentRun.minds(for: AgentRoute.current())
                XCTAssertTrue(minds.brain is ServerBrain, named)
                XCTAssertTrue(minds.engine is JevDecisionEngine, named)
                XCTAssertEqual(AgentDisclosure.rows(for: AgentRoute.current()), AgentDisclosure.rows, named)
                XCTAssertFalse(ChatToolExecutor().onOwnKey(), named)
            }
        }
        XCTAssertEqual(ProLLMClient.endpoint.absoluteString, "https://api.metawhisp.com/api/pro/agent")
    }

    private static func savedState() -> @MainActor () -> Void {
        let (l, s, d) = (LicenseService.shared, AppSettings.shared, UserDefaults.standard)
        let (plan, pro, cloud, trial) = (l.plan, l.isPro, l.hasCloudDictation, l.isTrial)
        let (on, usesPro, provider) = (s.browserAgentOn, s.textUsesPro, s.llmProvider)
        let keys = LLMProvider.allCases.map { ($0, s.apiKey(for: $0)) }
        let ultra = d.object(forKey: UltraFeatures.key)
        return {
            (l.plan, l.isPro, l.hasCloudDictation, l.isTrial) = (plan, pro, cloud, trial)
            (s.browserAgentOn, s.textUsesPro, s.llmProvider) = (on, usesPro, provider)
            for (provider, key) in keys { s.setAPIKey(key, for: provider) }
            if let ultra { d.set(ultra, forKey: UltraFeatures.key) } else { d.removeObject(forKey: UltraFeatures.key) }
        }
    }
}

private extension AgentRoute {
    var isOwnKey: Bool { if case .ownKey = self { true } else { false } }
}
