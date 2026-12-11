import Foundation

/// TASK-46 — which calendar meeting a call is, read from the screen (owner D4, 2026-12-08: the meeting is named from
/// what the screen shows, not by the clock alone; an early join is named from the start). The TASK-46 note of the same
/// decision: a call app shows what its window shows, else time; AC #5: no link match falls back to time as today.
///
/// 1. A meeting whose call link is the room on screen, running or starting within `earlyJoinWindow`: the one running
///    (latest start) before the next one up.
/// 2. A call with no room (a call app): a meeting whose title its window shows.
/// 3. The clock: the meeting running now (latest start), unless the screen contradicts it — a room on screen that
///    meeting does not link to — or it is the meeting of the recording just before (`excluding`).
enum CallMeetingMatch {
    static let earlyJoinWindow: TimeInterval = 15 * 60
    /// A shorter title ("Hi", "1:1") is found inside unrelated window titles too often to name a meeting.
    static let minimumTitleLength = 4

    static func pick(room: String?, windowTitle: String?, candidates: [CalendarOccurrence], now: Date,
                     excluding: String?) -> CalendarOccurrence? {
        let open = candidates.filter { $0.end > now && $0.start <= now.addingTimeInterval(earlyJoinWindow) }
        let running = open.filter { $0.start <= now }
        func latest(_ events: [CalendarOccurrence]) -> CalendarOccurrence? {
            events.max { ($0.start, $0.eventID) < ($1.start, $1.eventID) }
        }

        if let room {
            let linked = open.filter { $0.callRooms.contains(room) }
            if let match = latest(linked.filter { $0.start <= now })
                ?? linked.min(by: { ($0.start, $0.eventID) < ($1.start, $1.eventID) }) {
                return match
            }
        } else if let title = windowTitle?.lowercased(), !title.isEmpty {
            let shown = open.filter {
                guard let name = $0.rawTitle?.lowercased(), name.count >= minimumTitleLength else { return false }
                return title.contains(name)
            }
            if let match = latest(shown) { return match }
        }

        guard let byClock = latest(running.filter { $0.key != excluding }) else { return nil }
        if room != nil, !byClock.callRooms.isEmpty { return nil }
        return byClock
    }
}
