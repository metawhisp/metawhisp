import XCTest
@testable import MetaWhisp

/// When a screen hint may start, and how often.
///
/// Before: every saved screen started a run, about every 30 s, and the only
/// pacing counted cards that were SHOWN — 18,746 paid runs in 31 days on one
/// Mac. Now a run starts once per window arrival, after the user has stayed
/// 30 s without a break, inside a run budget, and never while a meeting
/// records. The budget is reserved exactly once, right before the request.
///
/// These tests drive the real scheduler, its real queue and its real watchdog
/// on a manual clock; only the model request is a fake.
@MainActor
final class HintRunSchedulerTests: XCTestCase {

    // MARK: - Harness

    struct Shot: Equatable {
        let id: Int
        let visit: UUID
        let opens: Bool
    }

    @MainActor
    final class ManualTime {
        var now: Date
        private var sleepers: [(due: Date, resume: CheckedContinuation<Void, Never>)] = []
        init(_ start: Date) { now = start }

        func sleep(_ seconds: TimeInterval) async {
            await withCheckedContinuation { c in
                sleepers.append((now.addingTimeInterval(seconds), c))
            }
        }

        func advance(_ seconds: TimeInterval) async {
            let target = now.addingTimeInterval(seconds)
            while true {
                await settle()
                let due = sleepers.enumerated()
                    .filter { $0.element.due <= target }
                    .min { $0.element.due < $1.element.due }
                guard let due else { break }
                sleepers.remove(at: due.offset)
                now = max(now, due.element.due)
                due.element.resume.resume()
            }
            now = target
            await settle()
        }

        /// The Mac slept: the clock moves on, nothing wakes until the next advance.
        func jump(_ seconds: TimeInterval) {
            now = now.addingTimeInterval(seconds)
        }

        func settle() async {
            for _ in 0..<60 { await Task.yield() }
        }
    }

    @MainActor
    final class Probe {
        var presence: VisitPresenceTracker.Presence?
        var mayRun = true
        var recording = false
        var cardPacingWait: TimeInterval = 0
        var limits = ScreenAgentPacing.balanced.runLimits
        var busy = false
        var deadline = ScreenAgentTimingPolicy.endToEndDeadline
        /// Items the fake model was asked about, in order.
        var requests: [Int] = []
        /// Runs handed to `perform`, reserved or not.
        var performed: [Int] = []
        var refusals = 0
        var deadlines = 0
        /// When set, the next request does not return until released.
        var holdNextRequest = false
        /// D1: the run found nothing on this Mac about the window and returns
        /// before the reservation.
        var skipReserve = false
        private var held: CheckedContinuation<Void, Never>?

        func releaseHeldRequest() {
            held?.resume()
            held = nil
        }

        func perform(_ shot: Shot, _ ticket: HintRunTicket) async {
            performed.append(shot.id)
            // D1: an empty lookup returns before the reservation and makes
            // no request.
            if skipReserve { return }
            do { try ticket.reserve() } catch { refusals += 1; return }
            requests.append(shot.id)
            if holdNextRequest {
                holdNextRequest = false
                busy = true
                await withCheckedContinuation { held = $0 }
                busy = false
            }
        }
    }

    private var dir: URL!
    private var time: ManualTime!
    private var probe: Probe!
    private var ledger: HintRunLedger!
    private var scheduler: HintRunScheduler<Shot>!
    private let monotonic = ContinuousClock.now

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HintRunSchedulerTests-\(UUID().uuidString)", isDirectory: true)
        time = ManualTime(Date(timeIntervalSince1970: 1_796_641_200))
        probe = Probe()
        ledger = HintRunLedger(fileURL: dir.appendingPathComponent("ledger.json"))
        let time = self.time!, probe = self.probe!
        scheduler = HintRunScheduler<Shot>(
            ledger: ledger,
            environment: .init(
                now: { time.now },
                visitOf: { ($0.visit, $0.opens) },
                presence: { probe.presence },
                mayRun: { probe.mayRun },
                isRecording: { probe.recording },
                cardPacingWait: { probe.cardPacingWait },
                limits: { probe.limits },
                isAssistantBusy: { probe.busy },
                sleep: { await time.sleep($0) },
                deadline: { probe.deadline },
                onDeadline: { _ in probe.deadlines += 1 }),
            perform: { await probe.perform($0, $1) })
    }

    override func tearDown() async throws {
        probe.releaseHeldRequest()
        scheduler.invalidate()
        try? FileManager.default.removeItem(at: dir)
    }

    /// The user is in `visit` from `at` seconds on, without a break.
    private func present(_ visit: UUID, since at: Int = 0) {
        probe.presence = .init(visitID: visit, since: monotonic + .seconds(at))
    }

    private func arrive(_ id: Int, _ visit: UUID) {
        present(visit, since: id * 1000)
        scheduler.note(Shot(id: id, visit: visit, opens: true))
    }

    // MARK: - Arrival and dwell

    func testAnArrivalStillPresentAfterThirtySecondsRunsOnce() async {
        let v = UUID()
        arrive(1, v)
        await time.advance(29)
        XCTAssertEqual(probe.requests, [])
        await time.advance(1)
        XCTAssertEqual(probe.requests, [1])
        XCTAssertEqual(ledger.runsToday(now: time.now), 1, "exactly one reservation")
    }

    func testLeavingBeforeThirtySecondsRunsNothing() async {
        let v = UUID()
        arrive(1, v)
        await time.advance(10)
        probe.presence = nil
        await time.advance(60)
        XCTAssertEqual(probe.requests, [])
        XCTAssertEqual(ledger.runsToday(now: time.now), 0)
    }

    /// Left for an excluded app and came back to the same window: the first
    /// thirty seconds were broken, so the clock starts again on return.
    func testAnInterruptedStayWaitsAFreshThirtySecondsAfterTheReturn() async {
        let v = UUID()
        arrive(1, v)
        await time.advance(10)
        present(v, since: 1500) // back, new stretch
        await time.advance(20)  // the original 30 s are up
        XCTAssertEqual(probe.requests, [], "an interrupted stay is not a stay")
        await time.advance(30)
        XCTAssertEqual(probe.requests, [1])
    }

    /// A window first seen mid-visit (Ultra was off when it opened) is not an
    /// arrival; the next opened visit is.
    func testAVisitFirstSeenMidWayIsNotAnArrival() async {
        let v = UUID()
        present(v)
        scheduler.note(Shot(id: 1, visit: v, opens: false))
        await time.advance(120)
        XCTAssertEqual(probe.requests, [])

        let w = UUID()
        arrive(2, w)
        await time.advance(30)
        XCTAssertEqual(probe.requests, [2], "the next arrival is the release")
    }

    func testTheRunReadsTheNewestScreenOfTheVisit() async {
        let v = UUID()
        arrive(1, v)
        await time.advance(10)
        scheduler.note(Shot(id: 2, visit: v, opens: false))
        await time.advance(20)
        XCTAssertEqual(probe.requests, [2])
    }

    func testANewGenerationOfAnAlreadyRunVisitStartsNothing() async {
        let v = UUID()
        arrive(1, v)
        await time.advance(30)
        XCTAssertEqual(probe.requests, [1])
        scheduler.note(Shot(id: 2, visit: v, opens: false))
        scheduler.note(Shot(id: 3, visit: v, opens: false))
        await time.advance(600)
        XCTAssertEqual(probe.requests, [1], "one run per visit")
    }

    func testTheNextArrivalAfterAConsumedVisitRuns() async {
        arrive(1, UUID())
        await time.advance(30)
        await time.advance(200) // past the run cooldown
        arrive(2, UUID())
        await time.advance(30)
        XCTAssertEqual(probe.requests, [1, 2])
    }

    // MARK: - Recording, toggles

    func testNothingRunsWhileAMeetingRecords() async {
        probe.recording = true
        arrive(1, UUID())
        await time.advance(60)
        XCTAssertEqual(probe.requests, [])
        XCTAssertEqual(ledger.runsToday(now: time.now), 0, "a skipped run spends nothing")
    }

    func testTheFirstArrivalAfterTheRecordingStopsRuns() async {
        probe.recording = true
        arrive(1, UUID())
        await time.advance(60)
        probe.recording = false
        arrive(2, UUID())
        await time.advance(30)
        XCTAssertEqual(probe.requests, [2])
    }

    /// A later row of the same visit can still carry generation 0 (the picture
    /// moved, the text did not). It is not an arrival: a dropped visit stays
    /// dropped, and the next opening is the release.
    func testALaterRowOfADroppedVisitDoesNotReopenIt() async {
        let v = UUID()
        probe.recording = true
        arrive(1, v)
        await time.advance(60)
        probe.recording = false
        scheduler.note(Shot(id: 2, visit: v, opens: false))
        await time.advance(120)
        XCTAssertEqual(probe.requests, [], "only an opening row arms a dwell")
        arrive(3, UUID())
        await time.advance(30)
        XCTAssertEqual(probe.requests, [3])
    }

    func testNothingRunsWhileTheFeatureIsOff() async {
        probe.mayRun = false
        arrive(1, UUID())
        await time.advance(60)
        XCTAssertEqual(probe.requests, [])
        probe.mayRun = true
        arrive(2, UUID())
        await time.advance(30)
        XCTAssertEqual(probe.requests, [2], "switching it back on releases the next arrival")
    }

    // MARK: - Cooldowns and their releases

    func testARunCooldownDefersTheVisitToItsEnd() async {
        arrive(1, UUID())
        await time.advance(30)          // run 1 reserved at t = 30
        let v = UUID()
        arrive(2, v)                    // arrives at t = 30
        await time.advance(30)          // dwell ends at t = 60: cooldown until t = 210
        XCTAssertEqual(probe.requests, [1])
        await time.advance(149)
        XCTAssertEqual(probe.requests, [1])
        await time.advance(1)
        XCTAssertEqual(probe.requests, [1, 2], "the cooldown end is the release")
    }

    func testADeferredVisitTheUserLeftIsDropped() async {
        arrive(1, UUID())
        await time.advance(30)
        arrive(2, UUID())
        await time.advance(30)
        probe.presence = nil
        await time.advance(300)
        XCTAssertEqual(probe.requests, [1])
    }

    func testTheCardCooldownDefersTheVisitToItsEnd() async {
        probe.cardPacingWait = 100
        arrive(1, UUID())
        await time.advance(30)
        XCTAssertEqual(probe.requests, [])
        probe.cardPacingWait = 0
        await time.advance(100)
        XCTAssertEqual(probe.requests, [1])
    }

    func testAVisitIsDeferredOnlyOnce() async {
        probe.cardPacingWait = 100
        arrive(1, UUID())
        await time.advance(30)
        await time.advance(100)         // still closed at the re-check
        await time.advance(1000)
        XCTAssertEqual(probe.requests, [], "a second wait is a drop, not a loop")
    }

    func testALaterRowDoesNotRestartAVisitThatWaitedOnce() async {
        let v = UUID()
        probe.cardPacingWait = 100
        arrive(1, v)
        await time.advance(30)
        await time.advance(100)         // still closed at the re-check: dropped
        probe.cardPacingWait = 0
        scheduler.note(Shot(id: 2, visit: v, opens: false))
        await time.advance(200)
        XCTAssertEqual(probe.requests, [], "the one re-arm is not renewed by a later row")
    }

    func testTheDailyCapDropsAndTheNextDayReleases() async throws {
        probe.limits = .init(minimumSecondsBetween: 0, dailyLimit: 1)
        arrive(1, UUID())
        await time.advance(30)
        arrive(2, UUID())
        await time.advance(30)
        XCTAssertEqual(probe.requests, [1])
        await time.advance(24 * 3600)
        arrive(3, UUID())
        await time.advance(30)
        XCTAssertEqual(probe.requests, [1, 3])
    }

    // MARK: - Queue promotion, busy, expiry: one reservation, one request

    /// The dwell (30 s) outlasts the deadline (10 s), so a visit waits in the
    /// queue only when a request is allowed longer; the queue must still
    /// promote it with one reservation.
    func testAQueuedVisitIsPromotedAndReservedOnce() async {
        probe.limits = .init(minimumSecondsBetween: 0, dailyLimit: 40)
        probe.deadline = 100
        probe.holdNextRequest = true
        arrive(1, UUID())
        await time.advance(30)          // run 1 starts at t = 30 and holds
        arrive(2, UUID())
        await time.advance(30)          // 2's dwell ends at t = 60: queued
        XCTAssertEqual(probe.requests, [1])
        probe.releaseHeldRequest()
        await time.advance(1)
        XCTAssertEqual(probe.requests, [1, 2])
        XCTAssertEqual(ledger.runsToday(now: time.now), 2, "one reservation per request")
        XCTAssertEqual(probe.refusals, 0)
    }

    /// The watchdog frees the queue at the deadline while the first request is
    /// still in flight; the next visit finds the assistant busy, spends nothing,
    /// and runs once the first request settles.
    func testABusyAssistantDefersTheVisitWithoutSpending() async {
        probe.limits = .init(minimumSecondsBetween: 0, dailyLimit: 40)
        probe.holdNextRequest = true
        arrive(1, UUID())
        await time.advance(30)          // run 1 starts, holds
        arrive(2, UUID())
        await time.advance(30)          // run 1 past its deadline; 2's dwell ends
        XCTAssertEqual(probe.deadlines, 1)
        XCTAssertEqual(probe.requests, [1])
        XCTAssertEqual(ledger.runsToday(now: time.now), 1, "busy spends nothing")
        probe.releaseHeldRequest()
        await time.advance(1)
        XCTAssertEqual(probe.requests, [1, 2])
        XCTAssertEqual(ledger.runsToday(now: time.now), 2)
    }

    /// The Mac sleeps while a request is out: when the watchdog finally runs,
    /// the queued visit has waited past the deadline and expires. Still present
    /// and unspent, it is re-armed once — and reserved once.
    func testAnExpiredQueuedVisitIsRearmedOnce() async {
        probe.limits = .init(minimumSecondsBetween: 0, dailyLimit: 40)
        probe.deadline = 100
        probe.holdNextRequest = true
        arrive(1, UUID())
        await time.advance(30)          // run 1 starts at t = 30 and holds
        arrive(2, UUID())
        await time.advance(30)          // 2 queued at t = 60
        time.jump(200)                  // asleep until t = 260
        await time.advance(0)           // the watchdog (due t = 130) runs now
        XCTAssertEqual(probe.deadlines, 1)
        XCTAssertEqual(probe.requests, [1], "run 1 is still out; 2 waits, spending nothing")
        probe.releaseHeldRequest()
        await time.advance(1)
        XCTAssertEqual(probe.requests, [1, 2])
        XCTAssertEqual(ledger.runsToday(now: time.now), 2)
    }

    func testAnExpiredVisitTheUserLeftIsDropped() async {
        probe.limits = .init(minimumSecondsBetween: 0, dailyLimit: 40)
        probe.deadline = 100
        probe.holdNextRequest = true
        arrive(1, UUID())
        await time.advance(30)
        arrive(2, UUID())
        await time.advance(30)
        probe.presence = nil
        time.jump(200)
        await time.advance(0)
        probe.releaseHeldRequest()
        await time.advance(60)
        XCTAssertEqual(probe.requests, [1])
    }

    func testInvalidateCancelsAPendingDwell() async {
        arrive(1, UUID())
        await time.advance(10)
        scheduler.invalidate()
        await time.advance(60)
        XCTAssertEqual(probe.requests, [])
    }

    /// D1 — the run found nothing on this Mac about the window and returned
    /// before the reservation. The visit is spent (the scheduler never performs
    /// a visit twice); the budget is not. Characterization of what the
    /// scheduler already does, pinned so a later change has to say so.
    func testARunThatSpendsNothingIsNeverPerformedAgainForThatVisit() async {
        probe.skipReserve = true
        let v = UUID()
        arrive(1, v)
        await time.advance(30)
        XCTAssertEqual(probe.performed, [1])

        scheduler.note(Shot(id: 2, visit: v, opens: false))
        await time.advance(600)
        XCTAssertEqual(probe.performed, [1], "more rows of the visit do not buy a second run")
        XCTAssertEqual(ledger.runsToday(now: time.now), 0, "a skipped run spends nothing")
        XCTAssertEqual(probe.requests, [], "and asks nothing")
    }
}
