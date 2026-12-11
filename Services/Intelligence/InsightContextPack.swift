import Foundation

extension StringProtocol {
    /// The first `limit` unicode scalars. Every size in the hint request is
    /// counted this way: one Swift Character can carry any number of combining
    /// marks ("a" plus 100,000 accents is one Character and 200,000 bytes), so
    /// a cap counted in Characters bounded nothing. A scalar is at most four
    /// bytes (Codex, re-review 2).
    func scalarPrefix(_ limit: Int) -> String {
        String(String.UnicodeScalarView(unicodeScalars.prefix(limit)))
    }
}

/// The user's own open work, put in front of the model instead of hoping it
/// asks for it.
///
/// The agent had `search_tasks` and `search_memories` available for its whole
/// life and called neither, not once, across 36 shipped comments and roughly
/// ninety-five model turns. Nothing was broken: the tools were declared, the
/// executor was wired, the JSON matched. The mandatory workflow in the prompt
/// simply names screen history and nothing else, so screen history is all the
/// model ever looked at — and a comment built only from screens can only ever
/// retell the screen the user is already reading.
///
/// The reference implementation does not make its model go looking either: the
/// user's facts are assembled and placed in the prompt before the call. This is
/// that, ported — with the same three rules it enforces.
///
///   1. A hard cap. Prompt context is a bounded intake, never an export of
///      everything the app knows.
///   2. Rejected and unconfirmed rows stay out. A fact the user has not agreed
///      to is not something to reason from.
///   3. What the user stated about themselves is kept apart from what the app
///      inferred, because the two do not deserve equal weight.
struct InsightContextPack: Equatable {

    /// One row the model may cite, carrying the id the evidence check knows it
    /// by. Injected records have to be citable, or a comment resting on a real
    /// open task gets killed as ungrounded and B makes things worse than A.
    struct Entry: Equatable {
        let id: String
        let text: String
    }

    /// Things the user said they would do, still open.
    var tasks: [Entry] = []
    /// Facts the user stated about themselves.
    var stated: [Entry] = []
    /// Facts the app worked out and the user confirmed.
    var inferred: [Entry] = []
    /// Earlier screens of the window the user is in, one line each.
    var pastScreens: [Entry] = []

    var isEmpty: Bool { tasks.isEmpty && stated.isEmpty && inferred.isEmpty && pastScreens.isEmpty }

    /// Every entry, for the evidence allowlist.
    var allEntries: [Entry] { tasks + stated + inferred + pastScreens }

    // MARK: - Bounds

    /// Ported caps. The reference bounds by row count; this also bounds by
    /// characters, because one pasted paragraph stored as a "fact" would
    /// otherwise eat the whole budget and push the screen itself out of the
    /// prompt.
    static let maxTasks = 30
    static let maxMemories = 40
    static let maxEntryChars = 220
    static let maxTotalChars = 4000

    /// Trim one record to something quotable without letting it dominate.
    static func clip(_ text: String) -> String {
        let squeezed = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard squeezed.unicodeScalars.count > maxEntryChars else { return squeezed }
        return squeezed.scalarPrefix(maxEntryChars) + "…"
    }

    /// Apply the total-character budget, spending it in priority order: open
    /// tasks first (a promise with a deadline outranks a fact about the user),
    /// then what the user said about themselves, then what the app inferred,
    /// then earlier screens of the window.
    ///
    /// The budget is spent on what `promptBlock()` renders: a section's heading
    /// when its first record goes in, and each record's indent, brackets and
    /// line break. Counting the entries alone let 15 tasks and 2 facts of 220
    /// characters render to 4,093 (Codex).
    func bounded() -> InsightContextPack {
        var remaining = Self.maxTotalChars
        func take(_ entries: [Entry], heading: String) -> [Entry] {
            var kept: [Entry] = []
            for entry in entries {
                let line = Self.line(entry).unicodeScalars.count + 1
                let cost = kept.isEmpty ? heading.unicodeScalars.count + 1 + line : line
                guard cost <= remaining else { break }
                remaining -= cost
                kept.append(entry)
            }
            return kept
        }
        var packed = InsightContextPack()
        packed.tasks = take(Array(tasks.prefix(Self.maxTasks)), heading: Self.tasksHeading)
        packed.stated = take(Array(stated.prefix(Self.maxMemories)), heading: Self.statedHeading)
        packed.inferred = take(Array(inferred.prefix(Self.maxMemories)), heading: Self.inferredHeading)
        packed.pastScreens = take(pastScreens, heading: Self.pastScreensHeading)
        return packed
    }

    // MARK: - Rendering

    /// The block that goes into the user prompt.
    ///
    /// Data, not instructions: each line is a record with the id the model must
    /// cite if it uses it. Deliberately not phrased as guidance — the workflow
    /// belongs in the system prompt and is not this type's business.
    func promptBlock() -> String {
        guard !isEmpty else { return "" }
        var lines: [String] = []
        if !tasks.isEmpty {
            lines.append(Self.tasksHeading)
            lines.append(contentsOf: tasks.map(Self.line))
        }
        if !stated.isEmpty {
            lines.append(Self.statedHeading)
            lines.append(contentsOf: stated.map(Self.line))
        }
        if !inferred.isEmpty {
            lines.append(Self.inferredHeading)
            lines.append(contentsOf: inferred.map(Self.line))
        }
        if !pastScreens.isEmpty {
            lines.append(Self.pastScreensHeading)
            lines.append(contentsOf: pastScreens.map(Self.line))
        }
        return lines.joined(separator: "\n")
    }

    static let tasksHeading = "OPEN TASKS (the user's own, still not done):"
    static let statedHeading = "THE USER SAID THIS ABOUT THEMSELVES:"
    static let inferredHeading = "CONFIRMED FACTS ABOUT THE USER:"
    static let pastScreensHeading = "EARLIER SCREENS OF THIS WINDOW (from earlier visits, not the screen now):"

    /// One record as the prompt shows it, with the id the model must cite.
    static func line(_ entry: Entry) -> String { "  [\(entry.id)] \(entry.text)" }
}
