import Foundation

/// TASK-26 — what the app says of the plans, from one list: the paywall, Settings → Account and any upsell read here.
/// The numbers are the ones the server enforces (PLAN_ALLOWANCES in the worker) and the site's pricing page shows.
enum PlanFacts {
    struct Plan: Equatable {
        let name: String
        let price: String
        let per: String
        let lines: [String]
    }

    static let dictationMinutes = 1200
    static let meetingMinutes = 1200

    static let transcription = Plan(name: "Cloud dictation", price: "$5", per: "a month", lines: [
        "1,200 minutes of cloud dictation a month",
        "Then dictation goes on on your Mac",
    ])
    static let full = Plan(name: "Everything", price: "$15", per: "a month", lines: [
        "1,200 minutes of cloud dictation a month",
        "1,200 minutes of meetings a month",
        "AI polish, translation, MetaChat, summaries and voices",
    ])
    /// The $15 plan's trial, as the site sells it.
    static let trial = "7 days for $1.99"

    /// What Settings calls the account's plan.
    static func label(_ plan: LicensePlan, trial: Bool) -> String {
        switch plan {
        case .free: "Free plan"
        case .transcription: "\(transcription.name) · \(transcription.price) \(transcription.per)"
        case .full: trial ? "\(full.name) · trial" : "\(full.name) · \(full.price) \(full.per)"
        case .legacy: "Pro"
        }
    }

    /// The main window's plan pip: a paid plan is never called free.
    static func pip(_ plan: LicensePlan, trial: Bool) -> String {
        switch plan {
        case .free: "free"
        case .transcription: transcription.price
        case .full: trial ? "trial" : full.price
        case .legacy: "pro"
        }
    }

    /// The period's counts as Settings says them: minutes left of the minutes allowed, and the AI share used.
    static func countLines(_ usage: LicenseService.UsageInfo) -> [String] {
        func minutes(_ name: String, _ count: LicenseService.UsageInfo.Count) -> String {
            let left = max(0, Int(((count.limit - count.used) / 60).rounded(.down)))
            let all = Int((count.limit / 60).rounded())
            return "\(name): \(left.formatted()) of \(all.formatted()) min left"
        }
        var lines: [String] = []
        if let d = usage.dictation { lines.append(minutes("Cloud dictation", d)) }
        if let m = usage.meetings { lines.append(minutes("Meetings", m)) }
        if let s = usage.shared { lines.append(minutes("Cloud minutes", s)) }
        if let ai = usage.aiShareUsed { lines.append("AI: \(Int((ai * 100).rounded()))% used") }
        return lines
    }
}
