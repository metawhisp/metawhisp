import Foundation
import SwiftData

/// What this Mac already holds about the window the user is in: open tasks,
/// memories and earlier screens that share words with the window.
///
/// A hint used to buy its context: a relevance-gate call, then up to five paid
/// rounds of tool calls through the user's own history. The same rows are here.
/// This reads them by the window's own words — SwiftData only, keyword only, no
/// model, no network — and returns a small bounded pack for the one call.
///
/// Rows the user rejected or has not confirmed stay out, as they always did:
/// dismissed, completed or staged tasks; dismissed or unreviewed memories.
enum HintLocalLookup {

    /// Rows read per kind, newest first. Bounds the cost of a lookup, not
    /// only its result, so years of history do not make every hint slower.
    static let fetchBound = 200
    static let maxTasks = 15
    /// Stated and inferred together; each keeps its provenance.
    static let maxMemories = 15
    static let maxPastScreens = 12
    static let maxPastScreenChars = 200
    /// Shorter words ("q4", "to", "-") match almost anything.
    static let minTokenLength = 3

    // MARK: - Query

    /// The window's words, then the app's, lowercased and without accents,
    /// each once. An empty title leaves the app name alone.
    static func queryTokens(appName: String, windowTitle: String?) -> [String] {
        var seen: Set<String> = []
        return (words(in: windowTitle ?? "") + words(in: appName)).filter { seen.insert($0).inserted }
    }

    /// Words of `text` as the lookup compares them, in order.
    static func words(in text: String) -> [String] {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= minTokenLength }
    }

    // MARK: - Lookup

    /// - Parameter visitStartedAt: when the visit the hint is about began; the
    ///   past-screen lines are about what the user saw BEFORE it.
    static func lookup(in context: ModelContext, appName: String, windowTitle: String?,
                       visitStartedAt: Date) -> InsightContextPack {
        let query = Set(queryTokens(appName: appName, windowTitle: windowTitle))
        guard !query.isEmpty else { return InsightContextPack() }
        func score(_ text: String) -> Int { query.intersection(words(in: text)).count }

        var pack = InsightContextPack()

        var taskFetch = FetchDescriptor<TaskItem>(
            predicate: #Predicate { !$0.isDismissed && !$0.completed },
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        taskFetch.fetchLimit = fetchBound
        let tasks = ((try? context.fetch(taskFetch)) ?? [])
            .filter { $0.status != "staged" && $0.status != "dismissed" }
        pack.tasks = ranked(tasks, by: { score($0.taskDescription) }, newest: \.createdAt)
            .prefix(maxTasks)
            .map { .init(id: "t-\($0.id.uuidString.prefix(8))",
                         text: InsightContextPack.clip($0.taskDescription)) }

        var memoryFetch = FetchDescriptor<UserMemory>(
            predicate: #Predicate { !$0.isDismissed && !$0.needsReview },
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        memoryFetch.fetchLimit = fetchBound
        let memories = ranked((try? context.fetch(memoryFetch)) ?? [],
                              by: { score(($0.headline ?? "") + " " + $0.content) },
                              newest: \.createdAt)
        for memory in memories.prefix(maxMemories) {
            let entry = InsightContextPack.Entry(
                id: "m-\(memory.id.uuidString.prefix(8))",
                text: InsightContextPack.clip(memory.headline ?? memory.content))
            // What the user said about themselves is kept apart from what the
            // app worked out, so an inference is never quoted back as their word.
            if memory.kind == "stated" || memory.category == "user" {
                pack.stated.append(entry)
            } else {
                pack.inferred.append(entry)
            }
        }

        // The bound applies to EARLIER rows only: a long visit would otherwise
        // fill it with its own screens and push every earlier one out.
        var screenFetch = FetchDescriptor<ScreenContext>(
            predicate: #Predicate { $0.timestamp < visitStartedAt },
            sortBy: [SortDescriptor(\.timestamp, order: .reverse)])
        screenFetch.fetchLimit = fetchBound
        let screens = (try? context.fetch(screenFetch)) ?? []
        pack.pastScreens = ranked(screens, by: { score($0.windowTitle) }, newest: \.timestamp)
            .prefix(maxPastScreens)
            .map { .init(id: "s-\($0.id.uuidString.prefix(8))", text: line(for: $0)) }

        return pack.bounded()
    }

    /// Rows that share at least one word, most shared words first, then newest.
    private static func ranked<Row>(_ rows: [Row], by score: (Row) -> Int,
                                    newest date: KeyPath<Row, Date>) -> [Row] {
        rows.map { (row: $0, score: score($0)) }
            .filter { $0.score > 0 }
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.row[keyPath: date] > $1.row[keyPath: date] }
            .map(\.row)
    }

    /// One earlier screen as a line: where it was, then what it said.
    private static func line(for screen: ScreenContext) -> String {
        let text = "\(screen.appName) — \(screen.windowTitle): \(screen.ocrText)"
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.unicodeScalars.count > maxPastScreenChars else { return text }
        return text.scalarPrefix(maxPastScreenChars - 1) + "…"
    }
}
