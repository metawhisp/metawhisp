import XCTest
@testable import MetaWhisp

/// The run budget for screen hints.
///
/// The pacing that existed counted cards that were SHOWN. Most runs show
/// nothing, so nothing slowed the runs: 18,746 of them in 31 days on one Mac,
/// each a paid model request. This ledger counts runs — a reservation is taken
/// right before the request — and keeps the count in its own small file, so
/// deleting screen history does not hand the day's budget back.
///
/// Every gate here has a tested release: the cooldown ends, the day turns, a
/// clock moved back costs at most one cooldown.
@MainActor
final class HintRunLedgerTests: XCTestCase {

    private var dir: URL!
    private var berlin: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return c
    }()
    private let balanced = ScreenAgentPacing.balanced.runLimits

    /// 2026-12-07 12:00 Berlin (11:00 UTC).
    private let noon = Date(timeIntervalSince1970: 1_796_641_200)

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HintRunLedgerTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private var fileURL: URL { dir.appendingPathComponent("hint-run-ledger.json") }

    private func ledger() -> HintRunLedger {
        HintRunLedger(fileURL: fileURL, calendar: berlin)
    }

    // MARK: - Levels

    func testRunLimitsPerPacingLevel() {
        XCTAssertEqual(ScreenAgentPacing.quiet.runLimits,
                       .init(minimumSecondsBetween: 600, dailyLimit: 20))
        XCTAssertEqual(ScreenAgentPacing.balanced.runLimits,
                       .init(minimumSecondsBetween: 180, dailyLimit: 40))
        XCTAssertEqual(ScreenAgentPacing.frequent.runLimits,
                       .init(minimumSecondsBetween: 60, dailyLimit: 120))
    }

    // MARK: - First run, cooldown and its release

    func testAFreshLedgerAdmitsTheFirstRun() throws {
        let l = ledger()
        XCTAssertTrue(l.canReserve(now: noon, limits: balanced))
        try l.reserve(now: noon, limits: balanced)
        XCTAssertEqual(l.runsToday(now: noon), 1)
    }

    func testCanReserveNeverReserves() {
        let l = ledger()
        for _ in 0..<5 { _ = l.canReserve(now: noon, limits: balanced) }
        XCTAssertEqual(l.runsToday(now: noon), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path),
                       "a check must not write the file")
    }

    func testASecondRunInsideTheCooldownIsBlocked() throws {
        let l = ledger()
        try l.reserve(now: noon, limits: balanced)
        let soon = noon.addingTimeInterval(179)
        XCTAssertFalse(l.canReserve(now: soon, limits: balanced))
        XCTAssertThrowsError(try l.reserve(now: soon, limits: balanced))
        XCTAssertEqual(l.runsToday(now: soon), 1, "a refused reservation is not counted")
    }

    func testTheFirstRunAfterTheCooldownIsAdmitted() throws {
        let l = ledger()
        try l.reserve(now: noon, limits: balanced)
        let later = noon.addingTimeInterval(180)
        XCTAssertTrue(l.canReserve(now: later, limits: balanced))
        try l.reserve(now: later, limits: balanced)
        XCTAssertEqual(l.runsToday(now: later), 2)
    }

    // MARK: - Daily cap and its release

    func testTheRunPastTheDailyCapIsBlocked() throws {
        let l = ledger()
        var t = noon
        for _ in 0..<40 {
            try l.reserve(now: t, limits: balanced)
            t = t.addingTimeInterval(180)
        }
        XCTAssertEqual(l.runsToday(now: t), 40)
        XCTAssertFalse(l.canReserve(now: t, limits: balanced))
    }

    func testTheFirstArrivalOfTheNextLocalDayIsAdmitted() throws {
        let l = ledger()
        // 40 runs ending before Berlin midnight.
        var t = noon
        for _ in 0..<40 {
            try l.reserve(now: t, limits: balanced)
            t = t.addingTimeInterval(180)
        }
        XCTAssertFalse(l.canReserve(now: t, limits: balanced))
        // 2026-12-08 00:00:30 Berlin = 2026-12-07 23:00:30 UTC.
        let afterMidnight = Date(timeIntervalSince1970: 1_796_684_430)
        XCTAssertTrue(l.canReserve(now: afterMidnight, limits: balanced),
                      "the cap is per local day, not per UTC day")
        try l.reserve(now: afterMidnight, limits: balanced)
        XCTAssertEqual(l.runsToday(now: afterMidnight), 1)
    }

    func testTheCooldownSpanningMidnightUsesAbsoluteTime() throws {
        let l = ledger()
        // 23:59:00 Berlin on 2026-12-07.
        let late = Date(timeIntervalSince1970: 1_796_684_340)
        try l.reserve(now: late, limits: balanced)
        // 00:00:30 Berlin, 90 s later: a new day, but still inside the cooldown.
        let justAfter = late.addingTimeInterval(90)
        XCTAssertFalse(l.canReserve(now: justAfter, limits: balanced))
        XCTAssertTrue(l.canReserve(now: late.addingTimeInterval(180), limits: balanced))
    }

    // MARK: - Durability

    func testTheCountSurvivesARelaunch() throws {
        try ledger().reserve(now: noon, limits: balanced)
        let reopened = ledger()
        XCTAssertEqual(reopened.runsToday(now: noon), 1,
                       "a relaunch must not hand the day's budget back")
        XCTAssertFalse(reopened.canReserve(now: noon.addingTimeInterval(60), limits: balanced))
    }

    func testAFailedWriteDoesNotAdmitTheRun() throws {
        // The ledger's folder is a FILE, so the write cannot succeed.
        try FileManager.default.createDirectory(
            at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: dir)
        let l = ledger()
        XCTAssertThrowsError(try l.reserve(now: noon, limits: balanced))
        XCTAssertEqual(l.runsToday(now: noon), 0, "fail closed: an unrecorded run is not admitted")
        try? FileManager.default.removeItem(at: dir)
    }

    func testAnUnreadableFileBlocksTheRestOfTheDay() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: fileURL)
        let l = ledger()
        XCTAssertFalse(l.canReserve(now: noon, limits: balanced))
        XCTAssertThrowsError(try l.reserve(now: noon, limits: balanced))
    }

    func testAnUnreadableFileIsReleasedAtTheNextLocalDay() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: fileURL)
        XCTAssertFalse(ledger().canReserve(now: noon, limits: balanced))
        // A relaunch the next day must not find the same block again.
        let nextDay = noon.addingTimeInterval(24 * 3600)
        let reopened = ledger()
        XCTAssertTrue(reopened.canReserve(now: nextDay, limits: balanced))
        try reopened.reserve(now: nextDay, limits: balanced)
        XCTAssertEqual(reopened.runsToday(now: nextDay), 1)
    }

    /// Valid JSON with impossible values is as unreadable as broken JSON: a
    /// negative count would hand out more runs than the cap.
    func testANegativeCountBlocksTheRestOfTheDay() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"day":"2026-12-07","count":-1}"#.utf8).write(to: fileURL)
        let l = ledger()
        XCTAssertFalse(l.canReserve(now: noon, limits: balanced))
        XCTAssertTrue(ledger().canReserve(now: noon.addingTimeInterval(24 * 3600), limits: balanced),
                      "the next local day releases it")
    }

    func testAMalformedDayBlocksTheRestOfTheDay() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"day":"yesterday","count":40}"#.utf8).write(to: fileURL)
        let l = ledger()
        XCTAssertFalse(l.canReserve(now: noon, limits: balanced))
        XCTAssertTrue(ledger().canReserve(now: noon.addingTimeInterval(24 * 3600), limits: balanced),
                      "the next local day releases it")
    }

    /// A day that does not exist on the calendar hides the count just as well
    /// as one that is not a date at all.
    func testAnImpossibleDateBlocksTheRestOfTheDay() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"day":"2026-02-31","count":40}"#.utf8).write(to: fileURL)
        let l = ledger()
        XCTAssertFalse(l.canReserve(now: noon, limits: balanced))
        XCTAssertTrue(ledger().canReserve(now: noon.addingTimeInterval(24 * 3600), limits: balanced),
                      "the next local day releases it")
    }

    func testANonCanonicalDayBlocksTheRestOfTheDay() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"day":"2026-12-7","count":40}"#.utf8).write(to: fileURL)
        XCTAssertFalse(ledger().canReserve(now: noon, limits: balanced))
    }

    // MARK: - Clock moved back

    func testAClockMovedBackCostsAtMostOneCooldown() throws {
        let l = ledger()
        try l.reserve(now: noon, limits: balanced)
        // The clock jumps back an hour.
        let back = noon.addingTimeInterval(-3600)
        XCTAssertFalse(l.canReserve(now: back, limits: balanced))
        XCTAssertTrue(l.canReserve(now: back.addingTimeInterval(180), limits: balanced),
                      "a last run in the future must not block until the clock catches up")
    }

    /// The clamp is written down once: relaunching after the clock moved back
    /// must not move the cooldown's start again.
    func testARelaunchAfterTheClockMovedBackDoesNotExtendTheCooldown() throws {
        try ledger().reserve(now: noon, limits: balanced)
        let back = noon.addingTimeInterval(-3600)
        XCTAssertFalse(ledger().canReserve(now: back, limits: balanced))
        let relaunch = back.addingTimeInterval(120)
        XCTAssertEqual(ledger().secondsUntilAllowed(now: relaunch, limits: balanced), 60,
                       "anchored where the clock was first found behind, not at each relaunch")
    }

    /// The same, when the running ledger is the one that finds the clock behind.
    func testTheRunningLedgerWritesTheClockRollbackDownForTheNextLaunch() throws {
        let l = ledger()
        try l.reserve(now: noon, limits: balanced)
        let back = noon.addingTimeInterval(-3600)
        XCTAssertFalse(l.canReserve(now: back, limits: balanced))
        let relaunch = back.addingTimeInterval(120)
        XCTAssertEqual(ledger().secondsUntilAllowed(now: relaunch, limits: balanced), 60,
                       "a relaunch must not move the cooldown's start again")
    }
}
