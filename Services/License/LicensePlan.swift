import Foundation

/// TASK-26 — the plan an account pays for, as the server names it on the license, and what each opens.
///
/// - Free: no active license; dictation on this Mac.
/// - Transcription ($5/month): cloud dictation only.
/// - Full ($15/month): cloud dictation and every paid feature.
/// - Legacy Pro: a subscription bought before the plans; everything, as sold. A license restored from before the
///   change carries "pro" or no plan at all, so nobody who paid loses anything on update. The server's usage answer
///   names it "legacy" (Codex app review 2): the same plan.
///
/// The server decides every paid request; this is what the app shows and asks for. A plan name this app does not know
/// opens no more than the least paid plan.
enum LicensePlan: Equatable {
    case free, transcription, full, legacy

    init(serverPlan: String?, active: Bool) {
        guard active else { self = .free; return }
        switch serverPlan ?? "" {
        case "transcription": self = .transcription
        case "full": self = .full
        case "pro", "legacy", "": self = .legacy
        case "free": self = .free
        default: self = .transcription
        }
    }

    /// Dictation may go to the cloud through the Pro proxy.
    var cloudDictation: Bool { self != .free }

    /// Every paid feature: meetings in the cloud, AI processing and translation, MetaChat, memory, summaries, voices,
    /// screen hints and the agent.
    var fullAccess: Bool { self == .full || self == .legacy }
}
