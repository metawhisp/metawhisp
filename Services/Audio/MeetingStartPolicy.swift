import Foundation

/// What a meeting does when a channel does not come up.
///
/// The two channels were not equals. A microphone that failed to start was
/// survivable: the meeting ran on system audio, the banner said the user's own
/// voice was missing, and `armMicRecovery` kept trying to bring the mic in. A
/// system channel that failed did the opposite — it aborted the whole meeting,
/// microphone included, and the user was left with a red banner and no
/// recording at all (owner's log, three calendar auto-starts: 2026-09-15
/// 08:30, 2026-09-16 08:30 and 12:00).
///
/// A meeting is abandoned only when there is nothing left to record. Pure, so
/// the rule is arguable without a meeting.
enum MeetingStartPolicy {

    enum Start: Equatable {
        /// Record with the channels named — one of them may be absent.
        case record(mic: Bool, system: Bool)
        /// Neither channel can record; there is no meeting to hold.
        case abandon
    }

    static func start(micAvailable: Bool, systemAvailable: Bool) -> Start {
        guard micAvailable || systemAvailable else { return .abandon }
        return .record(mic: micAvailable, system: systemAvailable)
    }

    /// How often a meeting asks for the channel it started without — and for
    /// how long: for as long as it runs. The first tries come ten seconds
    /// apart, for a ScreenCaptureKit that hiccups; then one every thirty
    /// seconds, a pace that cannot spin. There is no ceiling: system audio
    /// refused while the displays sleep comes back when they wake, and a
    /// chase that had given up after five tries left a two-hour meeting
    /// without the other side although the displays were back two minutes
    /// in (owner's log, 2026-12-10 08:30, TASK-59). The chase ends with the
    /// meeting, or when the channel joins.
    static let fastSystemJoinAttempts = 5
    static let systemJoinDelaySeconds: Double = 10
    static let slowSystemJoinDelaySeconds: Double = 30

    static func systemJoinDelay(afterAttempts attempts: Int) -> Double {
        attempts < fastSystemJoinAttempts ? systemJoinDelaySeconds : slowSystemJoinDelaySeconds
    }

    /// How long one attempt may take to bring the channel up. ScreenCaptureKit
    /// sets up in 100–500 ms; a setup that outlasts this is retired, so a late
    /// arrival tears itself down instead of recording into the void.
    static let systemJoinBudgetSeconds: Double = 5

    static func shouldChaseSystem(isRecording: Bool, systemUp: Bool) -> Bool {
        isRecording && !systemUp
    }
}

/// One meeting's chase for the system channel it started without, on the
/// meeting's own clock (seconds since its timeline began). Pure: the recorder
/// ticks it and does what it says.
struct SystemJoinEpisode {
    private(set) var attempts = 0
    /// When the attempt in flight was made; nil while none is.
    private(set) var attemptStartedAt: TimeInterval?
    private(set) var nextAttemptAt: TimeInterval

    init(now: TimeInterval) {
        nextAttemptAt = now + MeetingStartPolicy.systemJoinDelay(afterAttempts: 0)
    }

    func shouldAttempt(at now: TimeInterval) -> Bool {
        attemptStartedAt == nil && now >= nextAttemptAt
    }

    mutating func noteAttempt(at now: TimeInterval) {
        attempts += 1
        attemptStartedAt = now
    }

    /// The system says a display may be back (the displays or the Mac woke,
    /// the screen was unlocked): the next attempt is due now — or, with one in
    /// flight, the moment it ends without the channel. Once per signal burst:
    /// the pace after it is the pace before it.
    mutating func askNow(at now: TimeInterval) {
        if attemptStartedAt != nil {
            askedAgain = true
        } else {
            nextAttemptAt = min(nextAttemptAt, now)
        }
    }
    private var askedAgain = false

    /// The attempt in flight ended without the channel: the next one is due a
    /// delay after it, not after it was made, so a slow setup is not followed
    /// by another at once.
    mutating func attemptEnded(at now: TimeInterval) {
        attemptStartedAt = nil
        nextAttemptAt = askedAgain ? now : now + MeetingStartPolicy.systemJoinDelay(afterAttempts: attempts)
        askedAgain = false
    }
}
