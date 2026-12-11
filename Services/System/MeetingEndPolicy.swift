import Foundation

/// ITER-083 — the one rule for "is this meeting over", asked by both the
/// silence stop (`MeetingRecorder.endsOnQuiet`) and the calendar-end hard stop
/// (`CalendarEndStopDecision`). Before, both ended a recording on quiet alone:
/// on 2026-11-04 the calendar-end check cut a call 76 min in, 24 s after the
/// call detector had seen it, and the call was recorded again 14 s later.
///
/// A call the detector saw lately holds the recording through a quiet stretch.
/// The detector sees a window, not a connection, so a tab left open after the
/// call looks the same as a silent call: 15 minutes with nobody saying
/// anything on either channel ends the recording anyway. That is the accepted
/// trade-off, and the ceiling of the hold; the 240-minute cap stays above it.
///
/// TASK-46 — where the call apps' audio is read (macOS 14.4+), the connection
/// is seen (`RecordingCall`): a call still on is not ended by quiet at all
/// (owner D1, 2026-12-08: a recording runs until the user leaves the call); a
/// call that let go ends on the usual quiet, its window in front or not. The
/// window rule above is left for a Mac without that audio. Above both: the
/// person and the recorder's cap.
enum MeetingEndPolicy {
    /// A sighting this recent counts as "the call is on" (the calendar-end
    /// check's re-check interval).
    static let callSeenWithinSeconds: TimeInterval = 300
    /// Quiet this long ends a recording whatever the detector says.
    static let quietCeilingSeconds: TimeInterval = 900

    /// - Parameters:
    ///   - quietFor: how long both channels have been continuously quiet.
    ///   - quietNeeded: the quiet a stop asks for when no call is seen.
    ///   - call: the recording's call from its app's audio (TASK-46); `unknown` without audio data.
    static func quietEnds(quietFor: TimeInterval, quietNeeded: TimeInterval,
                          lastCallSeenAt: Date?, now: Date, call: RecordingCall = .unknown) -> Bool {
        switch call {
        case .live:
            return false
        case .letGo:
            return quietFor >= min(quietNeeded, quietCeilingSeconds)
        case .unknown:
            if quietFor >= quietCeilingSeconds { return true }
            guard quietFor >= quietNeeded else { return false }
            return !callSeen(lastCallSeenAt, now: now)
        }
    }

    static func callSeen(_ lastCallSeenAt: Date?, now: Date) -> Bool {
        lastCallSeenAt.map { now.timeIntervalSince($0) <= callSeenWithinSeconds } ?? false
    }
}

/// ITER-083 — what a stop was, from its reason. It decides what may start next
/// (`MeetingAutoStartGate`): a person's stop holds the call for good, the next
/// event's start begins that event, and the app's own end holds only the window
/// still in front.
enum StopOutcome: Equatable {
    /// A person stopped it: the record button, the card, the dictation card.
    case refusal
    /// The user moved to another call (`CallChangeTracker`, reason `call-changed:<call>`).
    case transition
    /// The app's end rule: the calendar-end check, the silence stop, the cap.
    case ended

    static func of(stopReason: String) -> StopOutcome {
        if CalendarAutoStartRetry.isRefusal(stopReason: stopReason) { return .refusal }
        if stopReason.hasPrefix("call-changed") { return .transition }
        return .ended
    }
}

/// TASK-26 (owner, 2026-12-03, asked whether a running recording goes on: "stop it") — a meeting being recorded stops
/// when meetings stop being in force while the user's own switch stays on: the plan moved to $5, or on $5 the key that
/// opened calls no longer works for them (the provider switched, the key removed). The app's own end (`StopOutcome
/// .ended`): what was recorded is saved and transcribed, and the stop says why. The user's own switch turned off is
/// not this: it never stopped a recording, and does not now.
enum MeetingsClosedStop {
    static let reason = "meetings-closed"

    /// `step`: what the meetings' switch did (`ScreenSwitch`) as what is in force changed.
    static func stops(_ step: ScreenSwitch.Action?, choice: Bool, recording: Bool) -> Bool {
        step == .stop && choice && recording
    }
}
