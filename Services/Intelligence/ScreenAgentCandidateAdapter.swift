import Foundation

/// The bridge between what the model returns and what the director judges.
///
/// Production and the replay deck both go through this one function. That is
/// the point of its existence: the first version of the deck authored its own
/// citations and quotes, which meant it was testing the director against
/// evidence nobody in production would ever construct — it could never catch
/// this bridge lying. A fixture is now a prompt-shaped insight and a screen,
/// nothing more, exactly what production has.
enum ScreenAgentCandidateAdapter {

    static let evidenceID = "e1"

    /// A hint run's evidence: the screen, the year, and exactly the bounded
    /// pack the model was shown, by the ids it was shown them under. Both of
    /// the director's passes are built from the same pack, so a claim resting
    /// on the user's own record stays grounded when the frame is also checked.
    ///
    /// The runtime issues the evidence; the model never gets to. A claim drawn
    /// from a record the model was genuinely shown is grounded, and citing only
    /// the current screen silenced every such insight wholesale (Codex P0).
    static func evidence(
        contextID: UUID,
        ocrText: String,
        pack: InsightContextPack = InsightContextPack(),
        visualFacts: [ScreenAgentVisionResponse.VisualFact] = [],
        now: Date = Date()
    ) -> (evidence: ScreenAgentEvidence, ids: [String]) {
        var refs: [ScreenAgentEvidence.Ref] = [
            .init(id: evidenceID, contextID: contextID, text: ocrText)
        ]
        // The one fact the runtime knows that no screen shows: what year it
        // is. Without it, "the invite says 2025 — it's 2026" died as
        // ungrounded, because the correct year existed nowhere in evidence.
        // Year only: a full date would let "25" ground an invented count.
        let year = Calendar.current.component(.year, from: now)
        refs.append(.init(id: "d0", contextID: contextID, text: "current year: \(year)"))
        // ITER-069 — what the model was shown of the user's own store. A claim
        // grounded in a stored requirement or task is grounded.
        for entry in pack.allEntries {
            refs.append(.init(id: entry.id, contextID: contextID, text: entry.text))
        }
        // ITER-069 — what the vision model verified about this exact frame.
        // Server-issued IDs; the model never mints its own.
        for fact in visualFacts {
            refs.append(.init(id: fact.evidenceID, contextID: contextID, text: fact.statement))
        }
        return (ScreenAgentEvidence(refs), refs.map(\.id))
    }

    /// Only facts that speak about what the claim speaks about may license
    /// it. Vision returning "Logo is blue" used to unlock "Submit is
    /// disabled": any non-empty fact list bypassed needsVision wholesale,
    /// whatever the facts were about (Codex P1).
    static func supportingVisualIDs(
        facts: [ScreenAgentVisionResponse.VisualFact],
        claim: String
    ) -> [String] {
        facts.filter { fact in
            ScreenAgentDirector.sharesContent(fact.statement, claim)
                // A fact stating the OPPOSITE is refutation, not support —
                // "Submit is enabled" must not license "Submit is disabled"
                // just because they share a subject (deck case).
                && !ScreenAgentDirector.contradictsScreen(claim, screen: fact.statement)
        }
        .map(\.evidenceID)
    }

    static func candidate(
        from insight: ExtractedInsight,
        citing ids: [String] = [evidenceID]
    ) -> ScreenAgentDirector.Candidate {
        let headline = insight.headline?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (headline?.isEmpty == false) ? headline! : insight.body
        // Everything the user would read counts, headline and body both — a
        // body claiming an invented deadline is as wrong as a headline doing
        // it, and a body naming the referent is as specific as a headline
        // naming it (Codex P0: specificity judged on the headline alone
        // rejected insights whose detail lived in the body). When the headline
        // is empty the title already IS the body — joining them doubled the
        // text, and the second copy's capitalized first word read as a proper
        // noun, walking a nameless card past the vagueness check.
        let claim = title == insight.body ? title : title + " " + insight.body
        return .init(
            headline: title,
            body: insight.body,
            citedEvidenceIDs: ids,
            quote: InsightReferent.strongestAnchor(title),
            confidence: insight.confidence,
            namesReferent: InsightReferent.namesSomethingSpecific(claim),
            anchors: InsightReferent.hardAnchors(in: claim)
        )
    }
}
