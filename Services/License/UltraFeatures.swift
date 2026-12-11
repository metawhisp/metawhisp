import Foundation

/// U1 (owner, 2026-10-25): screen hints are not part of Pro — they cost more than the yearly plan brings in, and wait
/// for a plan of their own. Until then one local switch turns them on: off unless set by hand —
/// `defaults write com.metawhisp.app ultraPreview -bool true` — and never shown in the app. The agent left the switch
/// for the plan on 2026-12-02 (TASK-34, `AgentService.shared`).
///
/// Off, the screen hints, AI Advice and the realtime task reactor make no model call; their Settings are hidden. What
/// the user set for them is never written, so the switch on brings back exactly what they had.
enum UltraFeatures {
    /// The switch's key in the app's defaults.
    static let key = "ultraPreview"

    /// Whether the switch is on: only a stored `true` — read at each ask, never kept.
    static func isOn(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key)
    }
}
