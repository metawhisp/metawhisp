import XCTest
@testable import MetaWhisp

/// TASK-26 — what the app says of the plans comes from one list (PlanFacts), the same numbers the server enforces and
/// the site shows: $5 a month for cloud dictation, $15 a month for everything, 7 days for $1.99 on the $15 plan, 1,200
/// minutes of cloud dictation on both, 1,200 minutes of meetings on $15.
final class PlanFactsTests: XCTestCase {

    func test_thePricesAndTheTrial() {
        XCTAssertEqual(PlanFacts.transcription.price, "$5")
        XCTAssertEqual(PlanFacts.full.price, "$15")
        XCTAssertEqual(PlanFacts.transcription.per, "a month")
        XCTAssertEqual(PlanFacts.full.per, "a month")
        XCTAssertEqual(PlanFacts.trial, "7 days for $1.99")
    }

    func test_theAllowances_asTheServerCountsThem() {
        XCTAssertEqual(PlanFacts.dictationMinutes, 1200)
        XCTAssertEqual(PlanFacts.meetingMinutes, 1200)
        XCTAssertTrue(PlanFacts.transcription.lines.contains("1,200 minutes of cloud dictation a month"))
        XCTAssertTrue(PlanFacts.full.lines.contains("1,200 minutes of cloud dictation a month"))
        XCTAssertTrue(PlanFacts.full.lines.contains("1,200 minutes of meetings a month"))
        XCTAssertFalse(PlanFacts.transcription.lines.contains { $0.lowercased().contains("meeting") }, "$5 has no meetings")
    }

    func test_whatSettingsCallsEachPlan() {
        XCTAssertEqual(PlanFacts.label(.free, trial: false), "Free plan")
        XCTAssertEqual(PlanFacts.label(.transcription, trial: false), "Cloud dictation · $5 a month")
        XCTAssertEqual(PlanFacts.label(.full, trial: false), "Everything · $15 a month")
        XCTAssertEqual(PlanFacts.label(.full, trial: true), "Everything · trial")
        XCTAssertEqual(PlanFacts.label(.legacy, trial: false), "Pro")
    }

    /// The window's plan pip: a paid plan is never called free.
    func test_theWindowsPipNamesThePlan() {
        XCTAssertEqual(PlanFacts.pip(.free, trial: false), "free")
        XCTAssertEqual(PlanFacts.pip(.transcription, trial: false), "$5")
        XCTAssertEqual(PlanFacts.pip(.full, trial: false), "$15")
        XCTAssertEqual(PlanFacts.pip(.full, trial: true), "trial")
        XCTAssertEqual(PlanFacts.pip(.legacy, trial: false), "pro")
    }

    /// Settings' counts, in minutes left of the period's minutes, and the AI share as a percent.
    func test_theCountsAsSettingsSaysThem() {
        var usage = LicenseService.UsageInfo(used: 0, limit: 0, balance: 0, periodStart: nil)
        usage.dictation = .init(used: 600, limit: 72000)
        usage.meetings = .init(used: 0, limit: 72000)
        usage.aiShareUsed = 0.125
        XCTAssertEqual(PlanFacts.countLines(usage), ["Cloud dictation: 1,190 of 1,200 min left", "Meetings: 1,200 of 1,200 min left", "AI: 13% used"])
        var legacy = LicenseService.UsageInfo(used: 0, limit: 0, balance: 0, periodStart: nil)
        legacy.shared = .init(used: 6000, limit: 324_000)
        XCTAssertEqual(PlanFacts.countLines(legacy), ["Cloud minutes: 5,300 of 5,400 min left"])
    }

    /// The paywall offers the plans to Free and to $5 (who may move up), and "You have Pro" to every paid feature.
    func test_whoIsOfferedThePlans() {
        XCTAssertEqual(ProScreen.offer(plan: .free), .plans)
        XCTAssertEqual(ProScreen.offer(plan: .transcription), .plans)
        XCTAssertEqual(ProScreen.offer(plan: .full), .youHavePro)
        XCTAssertEqual(ProScreen.offer(plan: .legacy), .youHavePro)
    }
}
