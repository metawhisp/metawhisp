import XCTest
@testable import MetaWhisp

/// Codex app review 1, P1 5 — the plan follows the server's answer to the license key, not only a sign-in: the session
/// token is a one-time one, so after it expires the license key is all the app checks with. A move to $5 or to $15
/// made since is taken from that answer (`/api/usage` says the plan); an old server's answer without a plan changes
/// nothing. Through the shared license, put back after; the keychain refuses every write.
@MainActor
final class LicensePlanRefreshTests: XCTestCase {
    private var saved: (plan: String?, isPro: Bool, cloud: Bool, trial: Bool, key: String?, usage: LicenseService.UsageInfo?)!

    override func setUp() {
        let license = LicenseService.shared
        saved = (license.plan, license.isPro, license.hasCloudDictation, license.isTrial, license.licenseKey, license.usage)
        KeychainHelper.backend = LicenseActivationTests.RefusingKeychain()
    }

    override func tearDown() {
        KeychainHelper.backend = KeychainHelper.defaultBackend
        let license = LicenseService.shared
        license.plan = saved.plan
        license.isPro = saved.isPro
        license.hasCloudDictation = saved.cloud
        license.isTrial = saved.trial
        license.licenseKey = saved.key
        license.usage = saved.usage
    }

    /// The plan as an answer to the license key says it, taken as one under way now.
    private func adopt(_ answer: LicenseService.UsageInfo) {
        let license = LicenseService.shared
        license.licenseKey = "KEY-A"
        license.take(answer, for: license.usageRequest(key: "KEY-A"))
    }

    private func usage(plan: String?, trial: Bool = false) -> LicenseService.UsageInfo {
        var info = LicenseService.UsageInfo(used: 0, limit: 0, balance: 0, periodStart: nil)
        info.plan = plan
        info.trial = trial
        return info
    }

    func test_aMoveToAnotherPlanIsTakenFromTheLicenseKeysAnswer() {
        let license = LicenseService.shared
        license.plan = "full"
        license.isPro = true
        license.hasCloudDictation = true
        adopt(usage(plan: "transcription"))
        XCTAssertEqual(license.licensePlan, .transcription)
        XCTAssertFalse(license.isPro)
        XCTAssertTrue(license.hasCloudDictation)
        adopt(usage(plan: "full", trial: true))
        XCTAssertEqual(license.licensePlan, .full)
        XCTAssertTrue(license.isPro)
        XCTAssertTrue(license.isTrial)
    }

    /// Codex app review 2, P1 — legacy Pro's usage answer, as the server sends it, keeps every paid feature.
    func test_legacyProsUsageAnswerKeepsPro() throws {
        let license = LicenseService.shared
        license.plan = "pro"
        license.isPro = true
        license.hasCloudDictation = true
        let json = #"{"plan":"legacy","trial":false,"period_end_ms":1798600000000,"shared":{"used_s":6000,"limit_s":324000},"used":100,"limit":5400,"balance":5300}"#
        adopt(try XCTUnwrap(LicenseService.parseUsage(Data(json.utf8))))
        XCTAssertEqual(license.licensePlan, .legacy)
        XCTAssertTrue(license.isPro)
        XCTAssertNotNil(LicenseService.aiKey(plan: license.licensePlan, key: "KEY"))
    }

    func test_anOldServersAnswerWithoutAPlanChangesNothing() {
        let license = LicenseService.shared
        license.plan = "pro"
        license.isPro = true
        license.hasCloudDictation = true
        adopt(usage(plan: nil))
        XCTAssertEqual(license.licensePlan, .legacy)
        XCTAssertTrue(license.isPro)
    }

    /// Codex app review, P1 5 — an answer asked for before the plan was written by a sign-in or a verification is late:
    /// it takes nothing back, and one that came for another key is not taken at all (P2 9: not even its counts).
    func test_aLateAnswerIsNotTaken_NorOneForAnotherKey() {
        let license = LicenseService.shared
        license.licenseKey = "KEY-A"
        license.plan = "full"
        license.applyPlan(active: true)
        let early = license.usageRequest(key: "KEY-A")
        license.plan = "transcription"
        license.applyPlan(active: true)   // a verification says $5 meanwhile
        license.take(usage(plan: "full"), for: early)
        XCTAssertEqual(license.licensePlan, .transcription, "asked before the move to $5")
        license.take(usage(plan: "full"), for: license.usageRequest(key: "KEY-A"))
        XCTAssertEqual(license.licensePlan, .full)
        license.usage = nil
        license.take(usage(plan: "transcription"), for: license.usageRequest(key: "KEY-B"))
        XCTAssertNil(license.usage, "another account's counts")
        XCTAssertEqual(license.licensePlan, .full)
    }

    /// Codex app re-check, P1 — two answers of one key under way together: the one asked for later wins, whichever comes
    /// first, and neither holds the other back by coming.
    func test_ofTwoAnswersTheLaterAskedWins() {
        let license = LicenseService.shared
        license.licenseKey = "KEY-A"
        license.plan = "full"
        license.applyPlan(active: true)
        let a = license.usageRequest(key: "KEY-A"), b = license.usageRequest(key: "KEY-A")
        license.take(usage(plan: "full"), for: a)
        license.take(usage(plan: "transcription"), for: b)
        XCTAssertEqual(license.licensePlan, .transcription, "in order")
        let c = license.usageRequest(key: "KEY-A"), d = license.usageRequest(key: "KEY-A")
        license.take(usage(plan: "full"), for: d)
        license.take(usage(plan: "transcription"), for: c)
        XCTAssertEqual(license.licensePlan, .full, "the older answer came last")
    }

    /// Codex app re-check, P1 5 — a rejection of the license that comes late is not acted on: after a sign-in or a
    /// verification said the license is on, after a later answer came, or for another key, it signs nobody out.
    func test_aLateRejectionIsNotCurrent() {
        let license = LicenseService.shared
        license.licenseKey = "KEY-A"
        license.plan = "full"
        license.applyPlan(active: true)
        let asked = license.usageRequest(key: "KEY-A")
        XCTAssertTrue(license.isCurrent(asked))
        license.applyPlan(active: true)   // activated again meanwhile, the same key
        XCTAssertFalse(license.isCurrent(asked))
        let older = license.usageRequest(key: "KEY-A"), newer = license.usageRequest(key: "KEY-A")
        license.take(usage(plan: "full"), for: newer)
        XCTAssertFalse(license.isCurrent(older), "a later answer came")
        XCTAssertFalse(license.isCurrent(license.usageRequest(key: "KEY-B")), "another account")
        let last = license.usageRequest(key: "KEY-A")
        XCTAssertTrue(license.isCurrent(last))
        license.licenseKey = nil
        XCTAssertFalse(license.isCurrent(last), "signed out")
    }

    /// The probe after a rejected token is an answer like any other, and does nothing for an account signed out or
    /// changed while it was under way.
    func test_theProbeAnswersLikeTheMeter() throws {
        let code = try OnboardingWindowTests.codeLines(of: "Services/License/LicenseService.swift")
        let probe = try XCTUnwrap(code.firstIndex { $0.contains("await probeLicenseKey(key)") })
        let lines = code[probe...(probe + 8)]
        XCTAssertTrue(lines.contains { $0.contains("guard isCurrent(request) else { return }") }, "asked before any of its effects")
        XCTAssertTrue(lines.contains { $0.contains("take(info, for: request)") })
        XCTAssertEqual(code.filter { $0.contains("adoptPlan(from:") && !$0.contains("func ") }.count, 1, "one place adopts a plan: take")
    }

    func test_signingOutForgetsTheCounts() {
        let license = LicenseService.shared
        license.licenseKey = "KEY-A"
        license.usage = usage(plan: "full")
        license.licenseKey = "KEY-B"
        XCTAssertNil(license.usage, "another account")
        license.usage = usage(plan: "full")
        license.signOut()
        XCTAssertNil(license.usage)
    }

    /// Codex app review, P2 8 — the counts are asked for again while dictation runs in the cloud, at most every half hour.
    func test_theCountsGoStaleInHalfAnHour() {
        let now = Date()
        XCTAssertTrue(LicenseService.usageIsStale(askedAt: nil, now: now))
        XCTAssertFalse(LicenseService.usageIsStale(askedAt: now.addingTimeInterval(-29 * 60), now: now))
        XCTAssertTrue(LicenseService.usageIsStale(askedAt: now.addingTimeInterval(-31 * 60), now: now))
    }
}
