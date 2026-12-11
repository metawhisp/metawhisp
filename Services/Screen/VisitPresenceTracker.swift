import Foundation

/// Where the user is, as the capture owner knows it: the committed visit in
/// front, and since when without a break.
///
/// Presence is window identity, not pixels. A screenshot or a picture probe
/// that failed says nothing about where the user is, so the owner does not
/// clear presence for it; an excluded app in front, a withdrawn permission,
/// stopped capture or deleted history do clear it.
///
/// Only a COMMITTED visit is published. A capture tick proposes before the
/// screenshot and again from the snapshot, and an uncommitted opening mints a
/// fresh id each time; publishing a proposal would hand out an id that no saved
/// screen carries.
struct VisitPresenceTracker {

    struct Presence: Equatable {
        let visitID: UUID
        /// When this uninterrupted stretch began. Compared for equality only.
        let since: ContinuousClock.Instant
    }

    private var stretch: Presence?
    private var lastSeen: ContinuousClock.Instant?

    /// The capture owner committed `visitID` as the visit in front.
    mutating func committed(visitID: UUID, at now: ContinuousClock.Instant) {
        guard asleep.isEmpty else { return }
        if stretch?.visitID != visitID {
            stretch = Presence(visitID: visitID, since: now)
        }
        lastSeen = now
    }

    /// A tick saw the window in front, before any capture of it. Another
    /// window means the user left this visit now, whether or not the new
    /// window's capture lands; the same window keeps the stretch, so a failed
    /// capture of it changes nothing.
    mutating func observed(_ proposal: ContextVisitCoordinator.Proposal) {
        if case .opened = proposal { clear() }
    }

    /// What went to sleep. The Mac and its display sleep and wake separately.
    enum Sleeper { case system, display }

    /// Asleep: nobody can see the screen, so no commit is presence until the
    /// matching wake. A capture that lands while asleep (a probe already in
    /// flight) must not start or continue a stretch.
    private var asleep: Set<Sleeper> = []

    mutating func fellAsleep(_ sleeper: Sleeper) {
        asleep.insert(sleeper)
        clear()
    }

    /// The release of the sleep: the next commit starts a new stretch.
    mutating func woke(_ sleeper: Sleeper) {
        asleep.remove(sleeper)
    }

    /// Capture stopped, and with it the wake notifications: forget everything,
    /// sleep included, so capture that starts again is not stuck asleep.
    mutating func reset() {
        self = VisitPresenceTracker()
    }

    /// The user is not in a visit the capture owner may read.
    mutating func clear() {
        stretch = nil
        lastSeen = nil
    }

    /// The visit the user is in now, or nil. A sighting older than the visit
    /// coordinator's gap is over: the next sighting would open a new visit.
    func presence(at now: ContinuousClock.Instant) -> Presence? {
        guard let stretch, let lastSeen, now - lastSeen <= ContextVisitCoordinator.maxGapSeconds
        else { return nil }
        return stretch
    }
}
