import Foundation

/// One run's handle, shared by the run and its watchdog and nobody else.
///
/// The run reserves the budget through it exactly once, right before the model
/// request; a run that ends before that point spends nothing.
@MainActor
final class HintRunTicket {
    /// The run's journal row, set by the run, read by its watchdog.
    var journalID: UUID?
    private(set) var isReserved = false
    private var reserveAction: (() throws -> Void)?

    func arm(_ action: @escaping () throws -> Void) {
        reserveAction = action
    }

    /// Takes the run from the budget. Throws when the budget refuses or cannot
    /// record it; the caller must then not make the request.
    func reserve() throws {
        if isReserved { return }
        guard let reserveAction else { throw HintRunLedger.Refusal.notAdmitted }
        try reserveAction()
        isReserved = true
    }
}

/// When a screen hint may start.
///
/// A run starts once per window arrival, after the user has stayed in that
/// window for `ScreenAgentTimingPolicy.hintDwellSeconds` without a break, inside
/// the run budget (`HintRunLedger`), and never while a meeting records. Before
/// this, every saved screen started a run and nothing counted runs.
///
/// Every gate here has a release:
/// - left the window → the next arrival;
/// - interrupted and back in the same window → a fresh dwell from the return;
/// - run cooldown or card cooldown → one re-arm at the later end;
/// - assistant busy → one retry when the run in flight settles;
/// - expired in the queue → one re-arm;
/// - daily cap, recording, feature off → the next arrival.
///
/// The budget is reserved exactly once, by the run, right before its request
/// (`HintRunTicket.reserve`). The dwell and the queue only check.
@MainActor
final class HintRunScheduler<Item> {

    struct Environment {
        var now: @MainActor () -> Date
        /// The visit a saved screen belongs to, and whether it is the row that
        /// opened that visit. A later row can still carry generation 0 (the
        /// picture moved, the text did not), so generation cannot say it.
        var visitOf: @MainActor (Item) -> (id: UUID, opens: Bool)?
        var presence: @MainActor () -> VisitPresenceTracker.Presence?
        /// Agent toggle, capture toggle, screen permission, Ultra.
        var mayRun: @MainActor () -> Bool
        var isRecording: @MainActor () -> Bool
        /// Seconds until the shown-card pacing allows a card; 0 when open.
        var cardPacingWait: @MainActor () -> TimeInterval
        var limits: @MainActor () -> HintRunLedger.Limits
        var isAssistantBusy: @MainActor () -> Bool
        var sleep: @MainActor (TimeInterval) async -> Void
        var deadline: @MainActor () -> TimeInterval = { ScreenAgentTimingPolicy.endToEndDeadline }
        /// The watchdog released the queue while this run was still out.
        var onDeadline: @MainActor (HintRunTicket) -> Void
    }

    private struct VisitState {
        let visitID: UUID
        var armedSince: ContinuousClock.Instant?
        var newest: Item
        var waitRearmUsed = false
        var busyRetryPending = false
        var busyRetryUsed = false
        var expiryRetryUsed = false
    }

    private enum Verdict {
        case eligible
        case interrupted(ContinuousClock.Instant)
        case wait(TimeInterval)
        case drop(String)
    }

    private let ledger: HintRunLedger
    private let env: Environment
    private let perform: @MainActor (Item, HintRunTicket) async -> Void

    private var queue = ScreenAgentRunQueue<UUID>()
    private var state: VisitState?
    /// Visits whose run was reserved. Bounded; a visit is never run twice.
    private var consumed: [UUID] = []
    private var dwellTask: Task<Void, Never>?
    private var epoch = 0

    init(ledger: HintRunLedger, environment: Environment,
         perform: @escaping @MainActor (Item, HintRunTicket) async -> Void) {
        self.ledger = ledger
        self.env = environment
        self.perform = perform
    }

    var isRunning: Bool { queue.isRunning }

    /// A saved screen. Opens the dwell when it is a visit's first.
    func note(_ item: Item) {
        guard let visit = env.visitOf(item), !consumed.contains(visit.id) else { return }
        if var s = state, s.visitID == visit.id {
            s.newest = item
            state = s
            return
        }
        // Only the opening row is an arrival. A visit first seen mid-way
        // (opened while Ultra was off, say), or one already dropped or waited
        // out, does not come back on a later row; the next opening is the
        // release.
        guard visit.opens else { return }
        let presence = env.presence()
        state = VisitState(visitID: visit.id,
                           armedSince: presence?.visitID == visit.id ? presence?.since : nil,
                           newest: item)
        arm(after: ScreenAgentTimingPolicy.hintDwellSeconds)
    }

    /// History deleted or the feature reset: nothing pending survives.
    func invalidate() {
        epoch += 1
        dwellTask?.cancel()
        dwellTask = nil
        state = nil
        queue.cancelAll()
    }

    // MARK: - Dwell

    private func arm(after seconds: TimeInterval) {
        guard let visitID = state?.visitID else { return }
        dwellTask?.cancel()
        let token = epoch
        let sleep = env.sleep
        dwellTask = Task { @MainActor [weak self] in
            await sleep(seconds)
            guard !Task.isCancelled, let self, self.epoch == token else { return }
            self.dwellEnded(visitID)
        }
    }

    /// Checks only; the budget is reserved by the run.
    private func dwellEnded(_ visitID: UUID) {
        guard var s = state, s.visitID == visitID else { return }
        switch verdict(for: s) {
        case .eligible:
            submit(visitID)
        case .interrupted(let since):
            s.armedSince = since
            state = s
            arm(after: ScreenAgentTimingPolicy.hintDwellSeconds)
        case .wait(let seconds):
            guard !s.waitRearmUsed else { return drop(visitID, "waited once already") }
            s.waitRearmUsed = true
            state = s
            arm(after: seconds)
        case .drop(let reason):
            drop(visitID, reason)
        }
    }

    private func verdict(for s: VisitState) -> Verdict {
        guard let presence = env.presence(), presence.visitID == s.visitID else {
            return .drop("left the window")
        }
        guard presence.since == s.armedSince else { return .interrupted(presence.since) }
        guard env.mayRun() else { return .drop("feature off") }
        guard !env.isRecording() else { return .drop("meeting recording") }
        let now = env.now(), limits = env.limits()
        if ledger.isCapped(now: now, limits: limits) { return .drop("daily run cap") }
        let wait = max(ledger.secondsUntilAllowed(now: now, limits: limits), env.cardPacingWait())
        return wait > 0 ? .wait(wait) : .eligible
    }

    private func drop(_ visitID: UUID, _ reason: String) {
        if state?.visitID == visitID { state = nil }
        NSLog("[Proactive] hint for this window dropped — %@", reason)
    }

    // MARK: - Queue

    private func submit(_ visitID: UUID) {
        if case .startNow(let id, let permit) = queue.submit(visitID, at: env.now()) {
            Task { @MainActor [weak self] in await self?.drive(id, permit: permit) }
        }
    }

    /// Run one visit, then whatever waited. The watchdog releases the queue at
    /// the deadline even if the request is still out.
    private func drive(_ visitID: UUID, permit: ScreenAgentRunQueue<UUID>.RunPermit) async {
        let ticket = HintRunTicket()
        let sleep = env.sleep
        let deadline = env.deadline()
        let watchdog = Task { @MainActor [weak self] in
            await sleep(deadline)
            guard !Task.isCancelled, let self else { return }
            NSLog("[Proactive] run past deadline — releasing the queue")
            self.env.onDeadline(ticket)
            await self.settle(finishing: permit)
        }
        await admitAndPerform(visitID, ticket: ticket)
        watchdog.cancel()
        await settle(finishing: permit)
        retryBusyVisit()
    }

    private func admitAndPerform(_ visitID: UUID, ticket: HintRunTicket) async {
        guard var s = state, s.visitID == visitID, !consumed.contains(visitID) else { return }
        if env.isAssistantBusy() {
            if !s.busyRetryUsed {
                s.busyRetryPending = true
                state = s
            }
            return
        }
        switch verdict(for: s) {
        case .eligible:
            break
        case .interrupted, .wait, .drop:
            // Something changed while it waited in the queue; the dwell rules
            // decide again, with the same one-time releases.
            dwellEnded(visitID)
            return
        }
        ticket.arm { [weak self] in try self?.reserve(visitID) }
        await perform(s.newest, ticket)
    }

    private func reserve(_ visitID: UUID) throws {
        try ledger.reserve(now: env.now(), limits: env.limits())
        consumed.append(visitID)
        if consumed.count > 64 { consumed.removeFirst(consumed.count - 64) }
        if state?.visitID == visitID { state = nil }
    }

    private func settle(finishing permit: ScreenAgentRunQueue<UUID>.RunPermit) async {
        switch queue.finish(permit, at: env.now()) {
        case .startNow(let next, let nextPermit):
            await drive(next, permit: nextPermit)
        case .expired(let visitID):
            guard var s = state, s.visitID == visitID, !s.expiryRetryUsed else { return }
            s.expiryRetryUsed = true
            state = s
            dwellEnded(visitID)
        default:
            break
        }
    }

    /// A visit refused because the assistant was busy gets one retry once the
    /// request in flight has settled.
    private func retryBusyVisit() {
        guard var s = state, s.busyRetryPending, !env.isAssistantBusy() else { return }
        s.busyRetryPending = false
        s.busyRetryUsed = true
        state = s
        dwellEnded(s.visitID)
    }
}
