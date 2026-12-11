import XCTest
@testable import MetaWhisp

/// Where the user is, as the capture owner knows it.
///
/// A hint waits thirty seconds in a window before it may run, so something has
/// to say "the user is still in this window, and has been without a break".
/// The id of the last accepted screen could not: switching to an excluded app
/// leaves it untouched, so a user who left would still look present.
///
/// Presence follows the COMMITTED visit only. A tick proposes before the
/// capture and again from the snapshot; an uncommitted opening mints a fresh
/// id each time, so publishing a proposal would hand out ids no saved screen
/// carries.
final class VisitPresenceTrackerTests: XCTestCase {

    private let t0 = ContinuousClock.now

    func testNothingCommittedMeansNotPresent() {
        let tracker = VisitPresenceTracker()
        XCTAssertNil(tracker.presence(at: t0))
    }

    func testACommittedVisitIsPresent() {
        var tracker = VisitPresenceTracker()
        let visit = UUID()
        tracker.committed(visitID: visit, at: t0)
        XCTAssertEqual(tracker.presence(at: t0)?.visitID, visit)
        XCTAssertEqual(tracker.presence(at: t0)?.since, t0)
    }

    func testStayingInTheSameVisitKeepsSince() {
        var tracker = VisitPresenceTracker()
        let visit = UUID()
        tracker.committed(visitID: visit, at: t0)
        tracker.committed(visitID: visit, at: t0 + .seconds(30))
        tracker.committed(visitID: visit, at: t0 + .seconds(60))
        XCTAssertEqual(tracker.presence(at: t0 + .seconds(60))?.since, t0,
                       "an uninterrupted stay is one stretch")
    }

    func testAnotherVisitStartsANewStretch() {
        var tracker = VisitPresenceTracker()
        tracker.committed(visitID: UUID(), at: t0)
        let other = UUID()
        tracker.committed(visitID: other, at: t0 + .seconds(10))
        XCTAssertEqual(tracker.presence(at: t0 + .seconds(10)),
                       .init(visitID: other, since: t0 + .seconds(10)))
    }

    /// An excluded app in front, permission withdrawn, capture stopped, history
    /// deleted: the owner clears presence.
    func testClearedMeansNotPresent() {
        var tracker = VisitPresenceTracker()
        tracker.committed(visitID: UUID(), at: t0)
        tracker.clear()
        XCTAssertNil(tracker.presence(at: t0 + .seconds(1)))
    }

    /// Left for an excluded app and came back to the same window: the visit id
    /// may survive (the coordinator's gap is 300 s), the stretch must not.
    func testReturningToTheSameVisitAfterAClearGivesANewSince() {
        var tracker = VisitPresenceTracker()
        let visit = UUID()
        tracker.committed(visitID: visit, at: t0)
        tracker.clear()
        tracker.committed(visitID: visit, at: t0 + .seconds(20))
        XCTAssertEqual(tracker.presence(at: t0 + .seconds(20)),
                       .init(visitID: visit, since: t0 + .seconds(20)))
    }

    /// No commit for longer than the coordinator's gap (sleep, a long stall):
    /// the next sighting would open a new visit anyway, so this one is over.
    func testAStaleSightingIsNotPresence() {
        var tracker = VisitPresenceTracker()
        tracker.committed(visitID: UUID(), at: t0)
        XCTAssertNotNil(tracker.presence(at: t0 + .seconds(300)))
        XCTAssertNil(tracker.presence(at: t0 + .seconds(301)))
    }

    /// The tick proposes window A before the capture; the user switches during
    /// the capture; the snapshot proposes and commits window B. Presence must
    /// be B — the id the saved screen row carries — not A's proposal.
    func testASwitchDuringCaptureFollowsTheCommittedVisit() {
        var coordinator = ContextVisitCoordinator()
        var tracker = VisitPresenceTracker()
        let clock = ContinuousClock.now
        let wall = Date()

        let tickProposal = coordinator.propose(
            .init(bundleID: "com.example.a", appName: "A", rawTitle: "Doc A",
                  windowID: nil, displayID: nil, contentHash: 1, frame: nil),
            at: clock, wallClock: wall)
        guard case .opened(let proposedA) = tickProposal else {
            return XCTFail("the first sighting opens a visit")
        }

        let snapshotProposal = coordinator.propose(
            .init(bundleID: "com.example.b", appName: "B", rawTitle: "Doc B",
                  windowID: nil, displayID: nil, contentHash: 2, frame: nil),
            at: clock, wallClock: wall)
        guard case .opened(let savedB) = snapshotProposal else {
            return XCTFail("the snapshot's window opens its own visit")
        }
        coordinator.commit(snapshotProposal, contentHash: 2, at: clock)
        tracker.committed(visitID: coordinator.current!.id, at: clock)

        XCTAssertEqual(tracker.presence(at: clock)?.visitID, savedB.id)
        XCTAssertNotEqual(tracker.presence(at: clock)?.visitID, proposedA.id)
    }

    // MARK: - What a tick sees, before anything is committed

    private func sighting(_ app: String, hash: Int = 1) -> ContextVisitCoordinator.Sighting {
        .init(bundleID: "com.example.\(app)", appName: app, rawTitle: "Doc \(app)",
              windowID: nil, displayID: nil, contentHash: hash, frame: nil)
    }

    /// The user left A for B and B's capture failed: the user is not in A.
    func testATickThatSeesAnotherWindowEndsThePresenceBeforeAnyCommit() {
        var coordinator = ContextVisitCoordinator()
        var tracker = VisitPresenceTracker()
        let clock = ContinuousClock.now
        let a = coordinator.propose(sighting("A"), at: clock, wallClock: Date())
        coordinator.commit(a, contentHash: 1, at: clock)
        tracker.committed(visitID: coordinator.current!.id, at: clock)

        let later = clock + .seconds(5)
        tracker.observed(coordinator.propose(sighting("B"), at: later, wallClock: Date()))
        XCTAssertNil(tracker.presence(at: later), "B has not landed, and the user is not in A")
    }

    func testATickThatSeesTheSameWindowKeepsThePresence() {
        var coordinator = ContextVisitCoordinator()
        var tracker = VisitPresenceTracker()
        let clock = ContinuousClock.now
        let a = coordinator.propose(sighting("A"), at: clock, wallClock: Date())
        coordinator.commit(a, contentHash: 1, at: clock)
        tracker.committed(visitID: coordinator.current!.id, at: clock)

        let later = clock + .seconds(5)
        tracker.observed(coordinator.propose(sighting("A"), at: later, wallClock: Date()))
        XCTAssertEqual(tracker.presence(at: later)?.visitID, coordinator.current!.id)
        XCTAssertEqual(tracker.presence(at: later)?.since, clock, "a failed capture of the same window keeps it")
    }

    // MARK: - Sleep

    /// The display slept while the user was in A, and a capture still landed
    /// before it woke: nobody saw the screen, so that commit is not presence.
    func testACommitWhileTheDisplaySleepsIsNotPresence() {
        var tracker = VisitPresenceTracker()
        let visit = UUID()
        tracker.committed(visitID: visit, at: t0)
        tracker.fellAsleep(.display)
        tracker.committed(visitID: visit, at: t0 + .seconds(21))
        XCTAssertNil(tracker.presence(at: t0 + .seconds(21)))
        XCTAssertNil(tracker.presence(at: t0 + .seconds(60)))
    }

    /// The release: the first commit after waking starts a new stretch.
    func testTheFirstCommitAfterWakingStartsANewStretch() {
        var tracker = VisitPresenceTracker()
        let visit = UUID()
        tracker.committed(visitID: visit, at: t0)
        tracker.fellAsleep(.display)
        tracker.woke(.display)
        tracker.committed(visitID: visit, at: t0 + .seconds(40))
        XCTAssertEqual(tracker.presence(at: t0 + .seconds(40)),
                       .init(visitID: visit, since: t0 + .seconds(40)))
    }

    /// The Mac and its display sleep separately: waking one is not waking both.
    func testWakingTheMacWhileTheDisplayStillSleepsIsStillAsleep() {
        var tracker = VisitPresenceTracker()
        let visit = UUID()
        tracker.fellAsleep(.system)
        tracker.fellAsleep(.display)
        tracker.woke(.system)
        tracker.committed(visitID: visit, at: t0)
        XCTAssertNil(tracker.presence(at: t0))
        tracker.woke(.display)
        tracker.committed(visitID: visit, at: t0 + .seconds(1))
        XCTAssertEqual(tracker.presence(at: t0 + .seconds(1))?.visitID, visit)
    }

    /// Stopping capture also stops listening for wake, so a reset forgets the
    /// sleep: monitoring that starts again is not stuck asleep.
    func testAResetForgetsTheSleep() {
        var tracker = VisitPresenceTracker()
        tracker.fellAsleep(.display)
        tracker.reset()
        let visit = UUID()
        tracker.committed(visitID: visit, at: t0)
        XCTAssertEqual(tracker.presence(at: t0)?.visitID, visit)
    }

    /// A clear for any other reason (an excluded app) does not end the sleep.
    func testAClearWhileAsleepKeepsTheSleep() {
        var tracker = VisitPresenceTracker()
        tracker.fellAsleep(.display)
        tracker.clear()
        tracker.committed(visitID: UUID(), at: t0)
        XCTAssertNil(tracker.presence(at: t0))
    }
}
