import Foundation

/// Whether a calendar event that already fired may fire again.
///
/// An event fired exactly once, ever. On 2026-09-17 08:30 one fired into a
/// closed lid — ScreenCaptureKit reported no displays, the microphone produced
/// nothing, and the meeting auto-stopped on silence three minutes later with
/// `mic=0 samples, system=0 samples`. The owner joined the call afterwards and
/// nothing re-armed: the event had spent its only trigger.
///
/// A retry needs a ceiling and a spacing, or a meeting nobody is holding is
/// reopened every second for an hour. Pure, so the rule is arguable without a
/// calendar.
enum CalendarAutoStartRetry {

    /// Attempts per event, the first one included.
    static let maxAttempts = 3

    /// Gate ticks between attempts — the loop runs about once a second, so
    /// this is roughly a minute.
    static let cooldownTicks = 60

    /// - Parameter declined: the person already turned this event's recording
    ///   off by hand. A retry exists for the meeting that started into an empty
    ///   room and gave up on its own — never to argue with someone who pressed
    ///   stop. Shipped without this, it restarted a meeting the owner had just
    ///   stopped, three times in four minutes (owner's log, 2026-09-22 18:31).
    /// Which stops came from the person. A meeting the recorder ended by
    /// itself — silence, the calendar event running out — may be retried; one
    /// a hand stopped may not. Matched here rather than at the call site so
    /// the list is one thing, with a test.
    static func isRefusal(stopReason: String) -> Bool {
        // `calendar-end-overrun-card-tap:<eventID>` carries the id after the
        // reason, so this matches inside the string rather than at its end.
        stopReason == "user-toggle" || stopReason.contains("card-tap")
    }

    /// - Parameter callInFront: a call window is the app in front. TASK-28, owner 2026-12-01: "try again while the meeting
    ///   runs — if the window is not active, do not try". An attempt that ran and heard nothing is tried again
    ///   only while the person is in the call; an event that never ran (its attempt given back, `attempts == 0`) is
    ///   a first start and needs no window.
    /// TASK-46 — the person is in this event's call (owner D3: B is recorded only once the user is in B's call).
    /// A call in front (`RecordingCallWatch.frontCall`: a browser's room, or a call app's own call), joined (its app
    /// plays the others; nil without audio data), not the call the person stopped by hand while they stay in it
    /// (`endedCallHeld`), and:
    /// - for an event with a call link, that link's room. A call app shows no room: its own call stands for a link it
    ///   hosts (a Zoom link joined in the Zoom app), any but the call that just ended;
    /// - for one without, any call but the one that just ended (its tab stays open after the call).
    static func inEventsCall(callInFront: Bool, frontCall: String?, eventRooms: Set<String>,
                             endedCall: String?, endedCallHeld: Bool, joined: Bool?) -> Bool {
        guard callInFront, joined != false else { return false }
        guard let frontCall else { return eventRooms.isEmpty }
        if endedCallHeld, frontCall == endedCall { return false }
        if frontCall.hasPrefix(CallMicState.nativePrefix) {
            let app = String(frontCall.dropFirst(CallMicState.nativePrefix.count).prefix { $0 != "#" })
            guard eventRooms.isEmpty || eventRooms.contains(where: { CallIdentity.isJoined($0, inApp: app) })
            else { return false }
            return frontCall != endedCall
        }
        return eventRooms.isEmpty ? frontCall != endedCall : eventRooms.contains(frontCall)
    }

    static func shouldRetry(attempts: Int, ticksSinceLast: Int,
                            isRecording: Bool, eventInProgress: Bool,
                            declined: Bool, callInFront: Bool) -> Bool {
        !declined
            && eventInProgress
            && !isRecording
            && attempts < maxAttempts
            && ticksSinceLast >= cooldownTicks
            && (attempts == 0 || callInFront)
    }
}
