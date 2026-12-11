import Foundation

/// How many screen-hint runs may start in a local day, and how far apart.
///
/// The pacing that came before counted cards that were SHOWN, and most runs
/// show nothing, so nothing bounded the runs — each of them a paid model
/// request. This ledger counts runs: a reservation is taken right before the
/// request, and a reservation that could not be written is a run that does not
/// happen.
///
/// It lives in its own small file, not in the screen history: «Delete screen
/// history» must not hand the day's budget back, and the file holds only a day,
/// a count and a time — no screen content.
@MainActor
final class HintRunLedger {

    struct Limits: Equatable {
        let minimumSecondsBetween: TimeInterval
        let dailyLimit: Int
    }

    enum Refusal: Error {
        case notAdmitted
    }

    private struct State: Codable, Equatable {
        var day: String
        var count: Int
        var lastRunAt: Date?
    }

    private let fileURL: URL
    private let calendar: Calendar
    private var state: State?
    private var loaded = false

    init(fileURL: URL = HintRunLedger.defaultURL, calendar: Calendar = .current) {
        self.fileURL = fileURL
        self.calendar = calendar
    }

    nonisolated static var defaultURL: URL {
        AppIdentity.current.supportDirectory.appendingPathComponent("hint-run-ledger.json")
    }

    // MARK: - Reading

    /// Runs reserved in the local day of `now`.
    func runsToday(now: Date) -> Int {
        guard let state = current(now: now), state.day == dayKey(now) else { return 0 }
        return state.count
    }

    /// The day's cap is reached. Released by the next local day.
    func isCapped(now: Date, limits: Limits) -> Bool {
        runsToday(now: now) >= limits.dailyLimit
    }

    /// Seconds until the cooldown since the last run has passed; 0 when it has.
    /// Absolute time, so a cooldown that spans midnight still holds.
    func secondsUntilAllowed(now: Date, limits: Limits) -> TimeInterval {
        guard let last = current(now: now)?.lastRunAt else { return 0 }
        return max(0, limits.minimumSecondsBetween - now.timeIntervalSince(last))
    }

    /// Whether a run could be reserved now. Never reserves.
    func canReserve(now: Date, limits: Limits) -> Bool {
        !isCapped(now: now, limits: limits) && secondsUntilAllowed(now: now, limits: limits) == 0
    }

    // MARK: - Reserving

    /// Takes one run from the budget and writes it down before returning.
    /// Throws when the budget refuses or the write fails; either way the run
    /// does not happen (fail closed).
    func reserve(now: Date, limits: Limits) throws {
        guard canReserve(now: now, limits: limits) else { throw Refusal.notAdmitted }
        let today = dayKey(now)
        let count = (state?.day == today ? state?.count ?? 0 : 0) + 1
        let next = State(day: today, count: count, lastRunAt: now)
        try write(next)
        state = next
    }

    // MARK: - Storage

    /// The state as of `now`, read from disk once per ledger.
    private func current(now: Date) -> State? {
        if !loaded {
            loaded = true
            state = load(now: now)
        }
        // A last run in the future means the clock moved back. Treated as
        // "just now": at most one cooldown of delay, never a block that waits
        // for the clock to catch up. Anchored once, where the clock was first
        // found behind, and written down so a relaunch does not move it again.
        // This is not a reservation: the count is untouched. A failed write
        // keeps the anchor in memory; a relaunch would then anchor later, a
        // longer cooldown and never a shorter one (fail closed).
        if var anchored = state, let last = anchored.lastRunAt, last > now {
            anchored.lastRunAt = now
            state = anchored
            try? write(anchored)
        }
        return state
    }

    private func load(now: Date) -> State? {
        guard let data = try? Data(contentsOf: fileURL) else {
            // No file yet: nothing reserved. Any other read failure lands in
            // the decode below as unreadable.
            return FileManager.default.fileExists(atPath: fileURL.path)
                ? unreadable(now: now) : nil
        }
        // Valid JSON with impossible values is as unreadable as broken JSON:
        // a negative count would hand out more runs than the cap, a day that
        // is not a day would hide the count.
        guard let decoded = try? JSONDecoder().decode(State.self, from: data),
              decoded.count >= 0, isRealDay(decoded.day)
        else { return unreadable(now: now) }
        return decoded
    }

    /// A day this ledger could have written: a date that exists on its
    /// calendar, in its own yyyy-MM-dd spelling. "2026-02-31" is not one.
    private func isRealDay(_ key: String) -> Bool {
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              let date = calendar.date(from: DateComponents(year: year, month: month, day: day))
        else { return false }
        return dayKey(date) == key
    }

    /// An unreadable ledger cannot prove the day's budget is unspent, so the
    /// rest of the day is treated as capped — and written down as such, so the
    /// next day reads a valid file and is released.
    private func unreadable(now: Date) -> State {
        let blocked = State(day: dayKey(now), count: Int(Int32.max), lastRunAt: nil)
        try? write(blocked)
        return blocked
    }

    private func write(_ state: State) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(state)
        try data.write(to: fileURL, options: .atomic)
    }

    private func dayKey(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
