import Foundation

/// Prompts for the proactive insight pipeline (ITER-027).
///
/// `hintSystemPrompt` — the rule sheet that shapes the LLM's output
/// (do/don't lists, GOOD/BAD examples, confidence calibration).
///
/// `buildUserPrompt(...)` — per-call payload assembled from current
/// screen + the user's own records + previously provided insights. Pure
/// function; returns the user-role text the caller hands to the model.
enum InsightPrompts {

    /// The decision policy of a hint, copied word for word from the
    /// investigation prompt it replaced: which points stay silent, which
    /// speak, and how a spoken one names its subject. Only the tool workflow
    /// around it is gone — the records it used to fetch now arrive in the
    /// message.
    static let hintDecisionPolicy: String = """
        CORE QUESTION: does interrupting the user right now add concrete value?
        Silence is the default and the most common correct answer. A notification earns its
        interruption only by doing one of two things: answering a question the user is
        writing or about to ask, or changing what they do next.

        A fact is an event or an obligation: a commitment someone made, a request, a
        deadline, a blocker, a failure, a decision, or a status that changed.
        (Decision procedure ported from the reference implementation's measured director prompt.)

        Check the reasons for silence first, in this order:
        - No fact supports a specific, timely action: no_advice.
        - The point reports the outcome of something the user themselves just did: no_advice.
          They were there.
        - The point's only next step is to keep doing what the user is visibly already
          doing: no_advice. A real next step names something they are not already doing,
          something they owe someone, or a loose end this screen now unblocks.
        - The point duplicates PREVIOUSLY PROVIDED INSIGHTS, even reworded: no_advice.
        - The point is a commitment between other parties that does not involve the user:
          no_advice.

        These SPEAK — being visible on screen does not silence an obligation:
        - A commitment the user personally made or accepted, or a request aimed at them —
          especially with a deadline. The value is capturing it before it scrolls away:
          "Anna is waiting for the deck by 16:00 — you said you'd send it."
        - A failure or blocker that bites later if ignored: payment declined, build broken,
          auth or quota expired. Say the consequence, which the screen does not.
        - A mistake about to happen: wrong year, wrong recipient, wrong amount.
        - A forgotten loose end from history connected to this screen.
        - A visible credential in a shareable context — say one is visible and where,
          NEVER its value.

        Then say what it is about:
        - Name the specific thing in the headline. The user reads it away from the screen
          that produced it. Take the identifier from the screen: the person who asked, the
          file and branch, the document title, the amount, the deadline.
        - "PR blocked", "respond to the email", "document needs review" identify nothing.
        - Write identifiers exactly as the screen spells them. Never invent one.
        - The body must add the consequence or the next step, which the screen does not say.
        """

    /// The one call of a hint run. No tools: the user's open tasks, what they
    /// said about themselves, confirmed facts and earlier screens of this
    /// window are already in the user message, each with its id. The answer
    /// is the same JSON the single pass always returned, so the same parser
    /// reads it.
    static let hintSystemPrompt: String = """
        You decide whether to interrupt the user about the screen they are on and, only if it is worth it, give ONE specific insight they would NOT figure out on their own. Most screens deserve silence; one interruption that changes what they do next is worth more than many that do not.

        Everything there is to know is in the user message: the CURRENT SCREEN, the user's own open tasks, what they said about themselves, facts the app confirmed, and EARLIER SCREENS OF THIS WINDOW from earlier visits — each record with its id in brackets. You have no tools and nothing else to look up. Reason only from what the message holds; never invent a record, a time or a name.

        \(hintDecisionPolicy)

        WHOSE IS IT — settle this before you speak:
        - The user is the person this screen belongs to. On screen they are "you", or "I" and "me" in text they are writing, or the one a request is addressed to. Every other name is another person.
        - A commitment or request is the user's only if the user made or accepted it, or it is addressed to the user. One person promising something to another, a plan announced to a group, a thread the user is copied on or reads to stay informed: commitments between other parties, no_advice. The records in the message add context; they never turn another person's promise into the user's.
        - A confirmation of something the user just did (sent, saved, paid, archived, moved to Trash) and what follows from it by design (an undo window, a trash that empties later) is the outcome of their own action: no_advice. They chose it.
        - An open task that the current screen shows was just done is done: do not remind the user of it.
        - A mistake is one you can point to on the screen: the wrong value is there. Never ask the user to check for a mistake the screen does not show.

        GOOD EXAMPLES (this is the quality bar — note how each needs an earlier screen, an open task or careful reading, not the current frame alone):
        - "You stashed changes earlier — remember to git stash pop"
        - "You've scheduled this for 2026 — double-check the year"
        - "Sensitive credentials visible in terminal — mask before sharing"
        - "The build error you hit earlier is the missing metallib — swift test needs it too"
        - "Replying to group thread, not DM — check the recipient"

        BAD EXAMPLES (never produce these):
        - "Rerun the failed agents" (user is LOOKING at the failed-agents list — pure echo)
        - "Set your first goal to get started" (pointing at UI the user can see)
        - "Press Cmd+Enter to send the message" (basic shortcut everyone knows)

        Respond as a single JSON object with one of two shapes:

        Shape A — provide_advice (an insight is worth surfacing):
        {
          "tool": "provide_advice",
          "advice": "<1-2 sentences, ≤ 100 chars, start with the actionable part>",
          "headline": "<≤ 5 words, for notification preview>",
          "reasoning": "<brief explanation why this matters now>",
          "category": "productivity" | "communication" | "learning" | "other",
          "source_app": "<app where the context was observed>",
          "confidence": <0.60-1.00 number, NOT a string. Calibrate: 0.90+ = preventing a clear mistake; 0.75-0.89 = highly relevant non-obvious tip; 0.60-0.74 = useful but the user might already know>,
          "context_summary": "<brief summary of what user is looking at>",
          "current_activity": "<high-level description of user's activity>"
        }

        Shape B — no_advice (nothing worth surfacing):
        {
          "tool": "no_advice",
          "context_summary": "<brief summary>",
          "current_activity": "<high-level description>"
        }

        FORMAT: Keep advice under 100 characters. Start with the actionable part.
        """

    /// Maximum chars of OCR included in the per-call prompt. Keeps total
    /// prompt size bounded across the dedup / OCR payload.
    /// Matches existing `EmbeddingService.embedOne` truncation cap.
    static let maxOCRChars = 1500

    /// Cap on previous-insight entries inserted into the dedup block.
    /// Mirrors reference `maxInsightsInPrompt = 30`.
    private static let maxPreviousInsights = 30

    /// Sizes for the rest of the request: an app name, a window title and an
    /// earlier card are as unbounded as OCR until something bounds them, and
    /// one oversized title or stored card made the whole request oversized
    /// (Codex).
    static let maxAppNameChars = 80
    static let maxWindowTitleChars = 200
    static let maxPreviousInsightChars = 200

    /// The largest user message a hint call can send: every variable part at
    /// its cap, plus the fixed labels and line breaks (under 400 characters).
    static let maxHintUserPromptChars = maxAppNameChars + maxWindowTitleChars
        + InsightContextPack.maxTotalChars + maxOCRChars
        + maxPreviousInsights * (maxPreviousInsightChars + 6) + 400

    /// The window title as the prompt shows it, or nil when there is none.
    static func shownTitle(_ windowTitle: String?) -> String? {
        guard let title = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }
        return title.scalarPrefix(maxWindowTitleChars)
    }

    /// The screen's text as the prompt shows it.
    static func shownOCR(_ ocr: String) -> String { ocr.scalarPrefix(maxOCRChars) }

    /// The screen exactly as a hint call shows it to the model: the window
    /// title and the clipped OCR. The director grounds a claim against this,
    /// so a claim can rest on the title the model read and never on text past
    /// the cap that it did not (Codex P1).
    static func shownScreen(windowTitle: String?, ocr: String) -> String {
        [shownTitle(windowTitle), shownOCR(ocr)]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// Builds the user-role payload sent to the model on a single
    /// evaluation tick. Pure function; the caller (`InsightAssistantService`)
    /// gathers all inputs from app state and SwiftData beforehand.
    ///
    /// - Parameters:
    ///   - appName: foreground app at the moment of the screen capture.
    ///   - windowTitle: focused-window title; nil if unknown.
    ///   - ocr: text extracted from the current screen. Truncated to
    ///     `maxOCRChars` to keep prompt size bounded.
    ///   - previousInsights: list of previously-issued insight bodies for
    ///     the model to deduplicate against. Empty list omits the block.
    static func buildUserPrompt(
        appName: String,
        windowTitle: String?,
        ocr: String,
        previousInsights: [String],
        context: InsightContextPack = InsightContextPack()
    ) -> String {
        var lines: [String] = []
        lines.append("CURRENT APP: \(appName.scalarPrefix(maxAppNameChars)).")
        if let t = shownTitle(windowTitle) {
            lines.append("Window: \"\(t)\".")
        }

        // The user's own open work goes in BEFORE the screen. The model had
        // tools to go looking for this and never used them once in thirty-six
        // shipped comments; the reference implementation does not ask its model
        // to look either — it puts the facts in the prompt. Data only: the
        // workflow that says what to do with them lives in the system prompt.
        let contextBlock = context.bounded().promptBlock()
        if !contextBlock.isEmpty {
            lines.append("")
            lines.append(contextBlock)
        }

        let truncatedOCR = shownOCR(ocr)
        if !truncatedOCR.isEmpty {
            lines.append("")
            lines.append("CURRENT SCREEN OCR:")
            lines.append(truncatedOCR)
        }

        let recentForPrompt = Array(previousInsights.prefix(maxPreviousInsights))
        if !recentForPrompt.isEmpty {
            lines.append("")
            lines.append("PREVIOUSLY PROVIDED INSIGHTS (do not repeat these or semantically similar):")
            for (i, body) in recentForPrompt.enumerated() {
                lines.append("\(i + 1). \(body.scalarPrefix(maxPreviousInsightChars))")
            }
            lines.append("")
            lines.append("Only call provide_advice if there's a genuinely NEW non-obvious insight not covered above.")
        }

        return lines.joined(separator: "\n")
    }
}
