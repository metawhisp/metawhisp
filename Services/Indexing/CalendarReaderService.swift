import EventKit
import Foundation
import SwiftData

/// Reads user's calendar events via EventKit, creates TaskItems for upcoming events,
/// extracts memories for recurring patterns.
///
/// EventKit (Apple-native) covers iCloud/Google/Exchange, no browser dependency.
/// spec://BACKLOG#Phase3.E3
@MainActor
final class CalendarReaderService: ObservableObject {
    @Published var isRunning = false
    @Published var lastError: String?
    @Published var lastSummary: String?
    @Published var lastRun: Date?

    private let llm = OpenAIService()
    private let settings = AppSettings.shared
    private var modelContainer: ModelContainer?
    private var timerTask: Task<Void, Never>?

    private let store = EKEventStore()

    /// Reads and asks for calendar access: EventKit's in the app, a test's own
    /// in tests — so no test can show the prompt or read a real calendar.
    var accessGranted: () -> Bool = {
        let status = EKEventStore.authorizationStatus(for: .event)
        return status == .fullAccess || status == .authorized
    }
    var askForAccess: (@MainActor (PermissionAsk) async -> Bool)?

    /// Look-back window for pattern analysis (memories).
    private let daysBack: Int = 30
    /// Look-forward window for task creation.
    private let daysForward: Int = 14
    /// Max events fed to LLM for memory extraction.
    private let maxEventsForLLM = 80
    /// Min confidence.
    private let minConfidence: Double = 0.7

    func configure(modelContainer: ModelContainer) {
        self.modelContainer = modelContainer
    }

    func startPeriodic(interval: TimeInterval) {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard let self, !Task.isCancelled else { return }
                await self.scanNow()
            }
        }
        NSLog("[Calendar] ✅ Periodic every %.0fs", interval)
    }

    func stopPeriodic() {
        timerTask?.cancel()
        timerTask = nil
    }

    // MARK: - Live event helpers

    /// ITER-075 step 1 (1.1) — the calendar occurrence running right now,
    /// whether or not it just started. `occurrenceStartingNow` only sees the
    /// first 65 seconds of an event, so an auto-start that captured nothing
    /// could not be tried again while the meeting itself was still going
    /// (2026-09-17 08:30).
    func occurrenceInProgress(maxDuration: TimeInterval = 4 * 3600) -> CalendarOccurrence? {
        let now = Date()
        return CalendarOccurrencePicker.running(
            in: candidates(from: now.addingTimeInterval(-maxDuration), to: now.addingTimeInterval(60)), at: now)
    }

    /// ITER-026 v2 — the occurrence that started within the last `lookback`
    /// seconds and has not ended. Used by the meeting auto-start fast tick to
    /// start the countdown the moment an event begins. `lookback` is 65 s so
    /// the 1-second poll catches every start even if a tick was skipped, and
    /// older events are not returned (no re-firing a stale event on launch).
    func occurrenceStartingNow(lookback: TimeInterval = 65) -> CalendarOccurrence? {
        let now = Date()
        return CalendarOccurrencePicker.startingNow(
            in: candidates(from: now.addingTimeInterval(-lookback), to: now.addingTimeInterval(60)),
            at: now, lookback: lookback)
    }

    /// TASK-46 — the meetings a call may be (`CallMeetingMatch`): running now or starting within the early-join window.
    func occurrencesForCall(maxDuration: TimeInterval = 4 * 3600) -> [CalendarOccurrence] {
        let now = Date()
        return candidates(from: now.addingTimeInterval(-maxDuration),
                          to: now.addingTimeInterval(CallMeetingMatch.earlyJoinWindow))
            .filter(\.counts).map(\.occurrence)
    }

    /// The occurrences EventKit expands in the window, each with its own start
    /// and end. Empty without calendar access.
    private func candidates(from start: Date, to end: Date) -> [CalendarCandidate] {
        let status = EKEventStore.authorizationStatus(for: .event)
        guard status == .fullAccess || status == .authorized else { return [] }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        return store.events(matching: predicate).compactMap { ev in
            guard let occurrence = CalendarOccurrence(eventID: ev.eventIdentifier, title: ev.title,
                                                      start: ev.startDate, end: ev.endDate,
                                                      attendees: Self.attendeeNames(ev.attendees),
                                                      callRooms: CallIdentity.rooms(inLinks: [ev.url?.absoluteString,
                                                                                              ev.location, ev.notes]))
            else { return nil }
            let declined = ev.attendees?.first(where: { $0.isCurrentUser })?.participantStatus == .declined
            return CalendarCandidate(occurrence: occurrence, isAllDay: ev.isAllDay,
                                     isCanceled: ev.status == .canceled, declinedByMe: declined)
        }
    }

    // MARK: - ITER-018 — Conversation ↔ EKEvent linker

    /// Link a single Conversation to the best-matching EKEvent in its time
    /// neighborhood. No-op if calendar permission was never granted, or if
    /// the conversation has no startedAt, or if no candidate scores above
    /// threshold (0.5).
    ///
    /// Score = 0.6 × time-overlap-fraction + 0.4 × title-similarity (Jaccard
    /// over lowercase tokens of length ≥ 3). Title weight is the secondary
    /// signal because meeting titles drift between auto-generated structured
    /// titles and the calendar event's actual subject.
    ///
    /// spec://iterations/ITER-018-calendar-cross-ref
    func linkConversation(_ convId: UUID) async {
        guard settings.calendarReaderEnabled else { return }
        guard let container = modelContainer else { return }
        // Cheap pre-check: if access was never granted, EKEventStore returns
        // empty results — no point even fetching.
        if #available(macOS 14.0, *) {
            let status = EKEventStore.authorizationStatus(for: .event)
            guard status == .fullAccess || status == .authorized else { return }
        }

        let ctx = ModelContext(container)
        var convDesc = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == convId })
        convDesc.fetchLimit = 1
        guard let conv = (try? ctx.fetch(convDesc))?.first else { return }
        // Skip if already linked (idempotent — backfill won't re-clobber a known link).
        guard conv.calendarEventId == nil else { return }
        // ITER-083 — a meeting whose recording carried its own context is
        // never guessed: its event, or the absence of one, is what was observed.
        guard Self.mayGuessEvent(for: conv) else { return }

        let convStart = conv.startedAt
        // Determine reasonable convEnd: last HistoryItem.createdAt for this conv,
        // or finishedAt if set, or convStart + 30 min as fallback.
        let convEnd: Date = {
            if let f = conv.finishedAt { return f }
            // Fetch latest HistoryItem.
            var hd = FetchDescriptor<HistoryItem>(
                predicate: #Predicate { $0.conversationId == convId },
                sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
            )
            hd.fetchLimit = 1
            if let last = (try? ctx.fetch(hd))?.first {
                return last.createdAt
            }
            return convStart.addingTimeInterval(30 * 60)
        }()
        // Padding window — we look 5 min before/after the conv span so that an
        // event scheduled slightly before user actually started recording still matches.
        let windowStart = convStart.addingTimeInterval(-5 * 60)
        let windowEnd   = convEnd.addingTimeInterval(5 * 60)

        let predicate = store.predicateForEvents(withStart: windowStart, end: windowEnd, calendars: nil)
        let candidates = store.events(matching: predicate).filter { ev in
            // Exclude declined / cancelled.
            if ev.status == .canceled { return false }
            if let me = ev.attendees?.first(where: { $0.isCurrentUser }),
               me.participantStatus == .declined { return false }
            // ITER-026 — exclude all-day events. Holiday calendars (e.g.
            // "Holidays in Serbia") emit 24h all-day rows that always
            // overlap any conversation, scoring `timeOverlapFraction = 1.0`
            // (= 0.6 score on its own → above 0.5 threshold). Result was
            // every meeting on May 1/2 getting auto-titled "Labor Day
            // Holiday". Real meetings are never all-day events.
            if ev.isAllDay { return false }
            return true
        }
        guard !candidates.isEmpty else { return }

        // Score each candidate.
        let convTitle = conv.title ?? ""
        var best: (event: EKEvent, score: Double)?
        for ev in candidates {
            let evTitle = ev.title ?? ""
            let timeScore = Self.timeOverlapFraction(
                a: (convStart, convEnd),
                b: (ev.startDate, ev.endDate)
            )
            let titleScore = Self.tokenJaccard(convTitle, evTitle)
            let score = 0.6 * timeScore + 0.4 * titleScore
            if best == nil || score > best!.score {
                best = (ev, score)
            }
        }

        guard let (matched, score) = best, score >= 0.5 else {
            NSLog("[Calendar] no event match for conv %@ (best score %.2f)",
                  convId.uuidString.prefix(8) as CVarArg, best?.score ?? 0)
            return
        }

        // Save link snapshot.
        conv.calendarEventId = matched.eventIdentifier
        conv.calendarEventTitle = matched.title
        conv.calendarEventStartDate = matched.startDate
        conv.calendarEventEndDate = matched.endDate
        let attendeeNames = Self.attendeeNames(matched.attendees)
        conv.calendarAttendeesJSON = (try? String(data: JSONEncoder().encode(attendeeNames), encoding: .utf8)) ?? "[]"
        conv.updatedAt = Date()
        try? ctx.save()
        NSLog("[Calendar] ✅ linked conv %@ → event %@ (title %d chars, score %.2f)",
              convId.uuidString.prefix(8) as CVarArg,
              matched.eventIdentifier ?? "(no id)", (matched.title ?? "").count, score)
    }

    /// Backfill: walk completed conversations missing a calendar link, attempt to
    /// link each. Bounded to last 90 days to avoid scanning all history.
    /// Called from AppDelegate on launch (after grant + after a small delay).
    func backfillCalendarLinks() async {
        guard settings.calendarReaderEnabled else { return }
        guard let container = modelContainer else { return }
        let ctx = ModelContext(container)
        let cutoff = Date().addingTimeInterval(-90 * 24 * 3600)
        var desc = FetchDescriptor<Conversation>(
            predicate: #Predicate {
                !$0.discarded
                && $0.status == "completed"
                && $0.calendarEventId == nil
                && $0.startedAt >= cutoff
            },
            sortBy: [SortDescriptor(\.startedAt, order: .reverse)]
        )
        desc.fetchLimit = 200
        let candidates = (try? ctx.fetch(desc)) ?? []
        guard !candidates.isEmpty else {
            NSLog("[Calendar] backfill links: nothing to do")
            return
        }
        NSLog("[Calendar] backfill links: %d conversations to attempt", candidates.count)
        var linked = 0
        for conv in candidates {
            await linkConversation(conv.id)
            // After save the row's calendarEventId either set or still nil.
            // Re-fetch for accurate counter — cheap on small results.
            if conv.calendarEventId != nil { linked += 1 }
            try? await Task.sleep(for: .milliseconds(20))
        }
        NSLog("[Calendar] backfill links: ✅ %d / %d linked", linked, candidates.count)
    }

    /// ITER-083 — only a meeting saved before recordings carried their own
    /// context may have its event guessed. Every guessing entry point (the
    /// close, the summary, the launch backfill) passes through
    /// `linkConversation`, which asks this.
    static func mayGuessEvent(for conv: Conversation) -> Bool {
        conv.recordingOrigin == nil
    }

    /// Display name preferred, falling back to the address's last component.
    static func attendeeNames(_ participants: [EKParticipant]?) -> [String] {
        (participants ?? []).compactMap { participant -> String? in
            if let name = participant.name, !name.isEmpty { return name }
            return participant.url.absoluteString.split(separator: ":").last.map(String.init)
        }
    }

    // MARK: - Linker scoring helpers (pure)

    /// Returns [0...1] — fraction of conversation duration that overlaps with the event.
    /// Falls back to a small reward (0.3) when the conv is zero-duration but lies inside
    /// the event window — useful for very short recordings made mid-meeting.
    static func timeOverlapFraction(a: (Date, Date), b: (Date, Date)) -> Double {
        let (aStart, aEnd) = a
        let (bStart, bEnd) = b
        let overlapStart = max(aStart, bStart)
        let overlapEnd = min(aEnd, bEnd)
        let overlap = overlapEnd.timeIntervalSince(overlapStart)
        let aDuration = max(1, aEnd.timeIntervalSince(aStart))
        if overlap <= 0 { return 0 }
        // Cap fraction at 1.0 — if conv is much shorter than event we still want full credit.
        return min(1.0, overlap / aDuration)
    }

    /// Token Jaccard similarity over lowercase alphanum tokens of length ≥ 3.
    /// Returns 0 when either side is empty or no overlap.
    static func tokenJaccard(_ a: String, _ b: String) -> Double {
        let tok = { (s: String) -> Set<String> in
            Set(s.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 3 })
        }
        let A = tok(a), B = tok(b)
        if A.isEmpty || B.isEmpty { return 0 }
        let inter = A.intersection(B).count
        let uni = A.union(B).count
        return uni == 0 ? 0 : Double(inter) / Double(uni)
    }

    /// Request Calendar permission (macOS 14+ uses requestFullAccessToEvents).
    @discardableResult
    func requestAccess(_ ask: PermissionAsk) async -> Bool {
        if #available(macOS 14.0, *) {
            do {
                let granted = try await store.requestFullAccessToEvents()
                return granted
            } catch {
                NSLog("[Calendar] Access request failed: %@", error.localizedDescription)
                return false
            }
        } else {
            return await withCheckedContinuation { cont in
                store.requestAccess(to: .event) { granted, _ in
                    cont.resume(returning: granted)
                }
            }
        }
    }

    /// Main scan: creates tasks from upcoming events + memories from patterns.
    /// The timer passes no `ask`: it reads the access and waits for it; SCAN
    /// NOW and Connect pass one (step-1 review #1).
    func scanNow(ask: PermissionAsk? = nil) async {
        guard !isRunning else { return }
        if !settings.calendarReaderEnabled || !hasLLMAccess { NSLog("[Calendar] scan skipped: calendarEnabled=%@ llmAccess=%@ (no API key, not Pro, local model not loaded)", settings.calendarReaderEnabled ? "yes" : "no", hasLLMAccess ? "yes" : "no") }
        guard settings.calendarReaderEnabled else { return }
        guard hasLLMAccess else { return }
        guard let container = modelContainer else { return }

        isRunning = true
        NSLog("[Calendar] scan start: window -%dd..+%dd, max %d events to LLM", daysBack, daysForward, maxEventsForLLM)
        defer {
            isRunning = false
            lastRun = Date()
        }

        // 1. Access — asked only for the user's own press.
        let granted: Bool
        if let ask {
            if let askForAccess { granted = await askForAccess(ask) } else { granted = await requestAccess(ask) }
        } else {
            granted = accessGranted()
        }
        guard granted else {
            lastError = "Calendar access denied. Grant in System Settings → Privacy & Security → Calendars."
            NSLog("[Calendar] ❌ Access not granted")
            return
        }

        // 2. Fetch events in window.
        let now = Date()
        let start = Calendar.current.date(byAdding: .day, value: -daysBack, to: now)!
        let end = Calendar.current.date(byAdding: .day, value: daysForward, to: now)!
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let events = store.events(matching: predicate)

        let ctx = ModelContext(container)

        // 3. Calendar events are NOT action items. Earlier versions bulk-
        // created `TaskItem(sourceApp: "Calendar")` for every upcoming event,
        // which produced ~10 fake tasks/day at the user's typical density —
        // the same titles already shown in the dashboard's TOMORROW block,
        // duplicated as "tasks" that never got auto-completed and rotted in
        // chat context for weeks. Action items now come ONLY from `TaskExtractor`
        // (LLM over conversation transcripts, with calendar context enrichment).
        // spec://iterations/ITER-026

        // 4. Send last N events (both past + upcoming) to LLM for pattern memories.
        let recentEvents = events.suffix(maxEventsForLLM)
        var memoryCount = 0
        if !recentEvents.isEmpty {
            memoryCount = await extractMemoriesFromEvents(Array(recentEvents), in: ctx)
        }

        try? ctx.save()
        lastSummary = "Memories: \(memoryCount) · Scanned \(events.count) events"
        NSLog("[Calendar] ✅ %@", lastSummary ?? "")
    }

    // MARK: - Memory extraction via LLM

    private func extractMemoriesFromEvents(_ events: [EKEvent], in ctx: ModelContext) async -> Int {
        let existingContents = fetchRecentMemoryContents(in: ctx, limit: 150)
        let prompt = buildMemoryPrompt(events: events, existing: existingContents)
        NSLog("[Calendar] memory extraction: %d events, %d existing memories in prompt, prompt %d chars", events.count, existingContents.count, prompt.count)

        do {
            let response: String
            // TASK-30 — the one route every feature uses.
            switch TextRoute.current() {
            case .local:
                response = try await LocalLLMService.shared.completeBlocking(
                    system: Self.memorySystemPrompt, user: prompt,
                    maxUserChars: 6000, maxTokens: 384)
            case .pro(let licenseKey):
                response = try await callProProxy(system: Self.memorySystemPrompt, user: prompt, licenseKey: licenseKey)
            case .ownKey(let setup):
                response = try await llm.complete(system: Self.memorySystemPrompt, user: prompt, setup: setup)
            case .none:
                return 0
            }

            let mems = parseMemories(response)
            NSLog("[Calendar] LLM returned %d memories (%d chars response)", mems.count, response.count)
            var added = 0
            for m in mems where m.confidence >= minConfidence {
                let trimmed = m.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if existingContents.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) { continue }
                let rec = UserMemory(
                    content: trimmed,
                    category: m.category,
                    sourceApp: "Calendar",
                    confidence: m.confidence,
                    windowTitle: nil,
                    contextSummary: nil,
                    conversationId: nil,
                    screenContextId: nil,
                    sourceFile: "calendar"
                )
                ctx.insert(rec)
                added += 1
            }
            return added
        } catch {
            NSLog("[Calendar] ❌ Memory extraction: %@", error.localizedDescription)
            return 0
        }
    }

    // MARK: - Prompt

    /// Focuses on patterns, not one-off events (insight applies here too).
    static let memorySystemPrompt = """
    You are an expert memory curator. You receive a user's recent and upcoming calendar events.
    Extract durable facts about the user's life based on PATTERNS (not one-off meetings).

    strict rules:
    - Each memory ≤ 15 words, start with "User".
    - Two categories: "system" / "interesting" (external wisdom — very rare from calendar).
    - DEFAULT TO EMPTY. Max 5 memories.

    ACCEPT (pattern-based):
    - Recurring meetings with named people ("User has weekly 1-on-1 with Alex on Tuesdays at 10am").
    - Regular routines ("User attends gym 3x per week"). Omit exact times if non-stable.
    - Named projects in recurring standups ("User runs MetaWhisp standup every Monday").
    - Named relationships from recurring events.
    - Domain activities ("User regularly travels between Moscow and Dubai").

    REJECT:
    - One-off events ("Meeting with John on April 22") — too volatile.
    - Generic meetings without names or recurrence.
    - Birthday reminders, Google Calendar imports without user context.
    - Anything applicable to any Mac user.

    Dedup against existing memories shown.

    Return JSON: {"memories": [{"content": "...", "category": "system|interesting", "confidence": 0.0-1.0}]}
    If nothing pattern-worthy: {"memories": []}

    CRITICAL: Respond with ONLY the JSON object. No prose, no markdown fences.
    """

    private func buildMemoryPrompt(events: [EKEvent], existing: [String]) -> String {
        var parts: [String] = []
        if !existing.isEmpty {
            parts.append("Existing memories (do NOT duplicate):")
            for m in existing.prefix(80) { parts.append("- \(m)") }
            parts.append("")
        }
        parts.append("Calendar events (recent + upcoming):")
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm"
        for ev in events {
            let title = ev.title ?? "Untitled"
            let start = df.string(from: ev.startDate)
            let attendees: String = {
                let participants = ev.attendees ?? []
                let names = participants.compactMap { $0.name ?? $0.url.absoluteString }.prefix(5)
                return names.isEmpty ? "" : " · with \(names.joined(separator: ", "))"
            }()
            let location = (ev.location?.isEmpty == false) ? " · @\(ev.location ?? "")" : ""
            parts.append("[\(start)] \(title)\(attendees)\(location)")
        }
        let joined = parts.joined(separator: "\n")
        if joined.count > 20000 { return String(joined.prefix(20000)) }
        return joined
    }

    // MARK: - Helpers

    private func fetchRecentMemoryContents(in ctx: ModelContext, limit: Int) -> [String] {
        var desc = FetchDescriptor<UserMemory>(
            predicate: #Predicate { !$0.isDismissed },
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        desc.fetchLimit = limit
        return ((try? ctx.fetch(desc)) ?? []).map { $0.content }
    }

    // MARK: - Parse

    private struct MemoryJSON: Decodable {
        let content: String
        let category: String
        let confidence: Double
    }
    private struct ResultJSON: Decodable {
        let memories: [MemoryJSON]
    }

    private func parseMemories(_ response: String) -> [MemoryJSON] {
        let extracted = extractJSONObject(from: response)
        guard let data = extracted.data(using: .utf8) else { return [] }
        guard let result = try? JSONDecoder().decode(ResultJSON.self, from: data) else { return [] }
        return result.memories.filter { m in
            m.content.split(separator: " ").count <= 15 && ["system", "interesting"].contains(m.category)
        }
    }

    private func extractJSONObject(from text: String) -> String {
        let stripped = text
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```", with: "")
        guard let start = stripped.firstIndex(of: "{") else {
            return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var depth = 0
        var inString = false
        var escape = false
        for idx in stripped[start...].indices {
            let ch = stripped[idx]
            if escape { escape = false; continue }
            if ch == "\\" { escape = true; continue }
            if ch == "\"" { inString.toggle(); continue }
            if inString { continue }
            if ch == "{" { depth += 1 }
            else if ch == "}" {
                depth -= 1
                if depth == 0 { return String(stripped[start...idx]) }
            }
        }
        return stripped.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Pro proxy

    private func callProProxy(system: String, user: String, licenseKey: String) async throws -> String {
        let url = URL(string: "https://api.metawhisp.com/api/pro/advice")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(licenseKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 45

        let body: [String: Any] = ["system": system, "user": user]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw ProcessingError.apiError("Calendar proxy HTTP \(http.statusCode)")
        }
        struct ProResponse: Decodable { let text: String }
        let result = try JSONDecoder().decode(ProResponse.self, from: data)
        return result.text
    }

    private var hasLLMAccess: Bool {
        // ITER-051 F1.3 — the local model is a first-class access path, same
        // as MemoryExtractor/TaskExtractor (the Memories screen already told
        // local-only users these readers work).
        TextRoute.current() != .none
    }
}
