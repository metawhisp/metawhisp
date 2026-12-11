import Foundation

/// TASK-37 — what the once-a-second look at the front window is for. Call detection follows Meeting Recording and
/// Auto-detect calls. The "a call started" card had one source, the screen monitor, which runs only while Screen
/// Context is in force, so with Screen Context off (or closed by the plan) no card ever appeared; auto-start was not
/// affected, having this look of its own.
enum CallWatch {
    struct Plan: Equatable {
        /// The front window may be looked at this second.
        let looks: Bool
        /// A change in what it shows goes to the card: only while the screen monitor, the card's other source, is
        /// not running — one source at a time, so a call is never announced twice.
        let feedsCard: Bool
        /// The auto-start gate is asked.
        let asksGate: Bool

        static let off = Plan(looks: false, feedsCard: false, asksGate: false)

        /// Whether the front window is read. The card's look keeps the Screen Context list, as the screen monitor's
        /// does: an app the list excludes is not read for it. Auto-start's look does not ask the list, as before.
        func reads(excludedApp: Bool) -> Bool {
            asksGate || tellsCard(excludedApp: excludedApp)
        }

        /// Whether what was read is told to the card.
        func tellsCard(excludedApp: Bool) -> Bool {
            feedsCard && !excludedApp
        }
    }

    static func plan(meetingsOn: Bool, autoDetect: Bool, autoStart: Bool, screenMonitorRuns: Bool) -> Plan {
        guard meetingsOn, autoDetect else { return .off }
        let feedsCard = !screenMonitorRuns
        return Plan(looks: autoStart || feedsCard, feedsCard: feedsCard, asksGate: autoStart)
    }
}
