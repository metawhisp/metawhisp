import CoreGraphics
import Foundation
import SwiftData

/// Proactive in-the-moment surfacing (ITER-027 v1 — text-only insight extraction).
///
/// As the user works ANYWHERE, MetaWhisp asks an LLM whether there's ONE
/// specific, non-obvious insight worth surfacing right now. Most ticks
/// return nothing — that's the point. When something fires, it's actionable:
/// *"Sensitive credentials visible — mask before sharing"*, *"Year 2026 —
/// did you mean 2027?"*, *"Stashed changes 2h ago — git stash pop"*.
///
/// Replaces the pre-027 cosine-retrieval pipeline that surfaced lists of
/// "тематически близких созвонов" — list noise that the user reasonably
/// described as "вода" (specs/health-reports/2026-05-08*.md).
///
/// Pipeline per `evaluateAndSurface(ctx:)` call:
///   1. Hard gates: `proactiveEnabled`, cooldown, OCR length, blacklist.
///      Most calls still exit early — but the gate is "is this a sensitive
///      context the user opted out of?" (blacklist), NOT "is this a
///      pre-approved composing app?" (the prior whitelist). Reference
///      (omi-style) keeps gating to blacklist + the LLM itself, on the
///      principle that the model is a better content filter than a
///      hardcoded app list. Whitelist was removed 2026-05-11 after audit
///      showed it dropped 14 days of work in Claude / Safari / Chrome /
///      Arc on the floor (all non-composing) → 1 surfaced insight in 14
///      days.
///   2. Look up what this Mac already holds about this window
///      (`HintLocalLookup`): open tasks, memories, earlier screens.
///   3. Call `InsightAssistantService.evaluate(...)` — the LLM is the
///      filter. It either returns an insight or `nil`.
///   4. Persist returned insight via `InsightStorage` (cross-restart dedup).
///   5. Push as a single-line `.proactive` MWNotification.
///
/// ITER-027.6 adds a vision pass for deeper-context insights ("you stashed
/// changes 2h ago" needs the frame looked at, not only its text).
@MainActor
final class ProactiveContextService: ObservableObject {
    @Published var isRunning = false
    @Published var lastSurfaceAt: Date?

    private let settings = AppSettings.shared
    private var modelContainer: ModelContainer?

    // ITER-027 dependencies. Wired by `configure(...)` from AppDelegate.
    private weak var insightAssistant: InsightAssistantService?
    private var insightStorage: InsightStorage?

    /// Min OCR chars to bother the LLM. Tiny windows have nothing to
    /// reason about; saves a proxy call.
    private let minContextChars = 80

    func configure(modelContainer: ModelContainer,
                   insightAssistant: InsightAssistantService) {
        self.modelContainer = modelContainer
        self.insightAssistant = insightAssistant
        self.insightStorage = InsightStorage(modelContainer: modelContainer)
        // ITER-027.4 — seed the dedup window from persisted insights so
        // the LLM doesn't repeat what it told the user before app restart.
        Task { [weak self] in
            guard let self,
                  let storage = self.insightStorage,
                  let assistant = self.insightAssistant else { return }
            let recent = await storage.loadRecent(limit: 50)
            assistant.seedDedup(from: recent)
            NSLog("[Proactive] dedup seeded with %d prior insights", recent.count)
        }
    }

    /// Called on every new `ScreenContext` row persisted (existing hook).
    /// Gated hard — most calls exit early without doing any work.
    /// ITER-064A.9 — purge fence, same shape as `ScreenExtractor` and
    /// `RealtimeScreenReactor` already have. This service was the one screen
    /// consumer the delete path did not invalidate, so an insight whose model
    /// call was in flight when the user deleted their screen history would come
    /// back, get saved as a memory, and be surfaced — derived entirely from
    /// rows that no longer exist.
    private var purgeEpoch = 0

    func invalidatePendingWork() {
        purgeEpoch += 1
        scheduler.invalidate()
    }

    /// Runs started, per local day and how far apart. Every saved screen used
    /// to start a paid run; this counts the runs themselves.
    private let runLedger = HintRunLedger()

    /// When a run may start: once per window arrival, after the user stayed
    /// there, inside the run budget. It owns the queue, the busy retry and the
    /// watchdog; a run reserves its budget through the ticket it is handed.
    private lazy var scheduler = HintRunScheduler<ScreenContext>(
        ledger: runLedger,
        environment: .init(
            now: { Date() },
            visitOf: { ctx in
                guard let screen = AppDelegate.shared?.screenContext,
                      let visit = screen.visitIdentity(for: ctx.id) else { return nil }
                return (visit.id, screen.opensVisit(ctx.id))
            },
            presence: { AppDelegate.shared?.screenContext.presentVisit },
            mayRun: { [weak self] in (self?.screenAgentIsOn ?? false) && UltraFeatures.isOn() },
            isRecording: { AppDelegate.shared?.meetingRecorder.isRecording ?? false },
            cardPacingWait: { [weak self] in self?.cardPacingWait ?? 0 },
            limits: { [weak self] in (self?.pacing ?? .balanced).runLimits },
            isAssistantBusy: { [weak self] in self?.insightAssistant?.isEvaluating == true },
            sleep: { seconds in
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            },
            // The journal hears about the timeout too — only a row still
            // "running" is marked, and a late real completion overwrites it as
            // `completedLate`. The ticket belongs to that one run alone.
            onDeadline: { ticket in
                if let id = ticket.journalID {
                    AppDelegate.shared?.screenAgentDelivery?.expireRun(runID: id)
                }
            }),
        perform: { [weak self] ctx, ticket in
            await self?.evaluateAndSurface(ctx: ctx, ticket: ticket)
        })

    /// ITER-070 — one pacing choice governs runs and cards alike.
    private var pacing: ScreenAgentPacing {
        ScreenAgentPacing(rawValue: settings.screenAgentPacing) ?? .balanced
    }

    /// Seconds until a card may be shown again; 0 when it may. A run whose card
    /// could not be shown is not worth paying for, so the run waits for it.
    private var cardPacingWait: TimeInterval {
        guard let since = AppDelegate.shared?.screenAgentDelivery?.secondsSinceLastPresented
        else { return 0 }
        return max(0, pacing.minimumSecondsBetween - since)
    }


    /// Read at the moment it is asked, never cached: the whole point is that
    /// the user can withdraw any of the three while the model is thinking.
    private var screenAgentIsOn: Bool {
        ScreenAgentDeliveryService.featureIsOn(
            agentEnabled: settings.proactiveEnabled,
            captureEnabled: settings.screenContextOn,
            hasScreenPermission: CGPreflightScreenCaptureAccess())
    }

    /// Called for every saved screen the fanout passes on. Starts nothing by
    /// itself: the scheduler opens a dwell on a window arrival and keeps the
    /// newest screen of that visit for the run.
    func onNewContext(_ ctx: ScreenContext) {
        scheduler.note(ctx)
    }

    // MARK: - Pipeline

    private func evaluateAndSurface(ctx: ScreenContext, ticket: HintRunTicket) async {
        // ITER-064A.9 — snapshot before any await, checked again after the model
        // call: the user can delete their screen history mid-flight.
        let epoch = purgeEpoch
        // ITER-067 — the identity of this run. There is one analysis per
        // captured context, so the context's own ID is the stable surrogate
        // until a durable run record exists: a fresh UUID per call made the
        // idempotency check inert, and one minted here would still not survive
        // a relaunch mid-run.
        let runID = ctx.id
        // ── Hard gates ────────────────────────────────────────────────
        guard settings.proactiveEnabled, settings.screenContextOn else { return }
        // Codex P0 — the fanout defers through unstructured tasks, so a
        // context can arrive here AFTER «Delete screen history» ran between
        // dispatch and start. Its OCR describes rows that no longer exist and
        // must not reach a model. After a purge there is no accepted screen,
        // so the identity check refuses exactly the smuggled context.
        guard AppDelegate.shared?.screenContext.lastAcceptedContextID == ctx.id else { return }
        // Card pacing, the run budget and a busy assistant are the scheduler's
        // to decide; it re-checks them right before handing the run here.
        guard ctx.ocrText.count >= minContextChars else { return }
        guard !isBlacklisted(appName: ctx.appName) else { return }
        // No composing-app whitelist (removed 2026-05-11). The LLM is the
        // content filter — it returns `no_advice` for screens that aren't
        // worth surfacing. Blacklist above is the only hardcoded gate; users
        // can extend it from Settings → Proactive blacklist for sensitive
        // contexts they don't want analyzed (banking, password vaults, etc).
        guard let assistant = insightAssistant,
              let storage = insightStorage else { return }
        guard let licenseKey = LicenseService.shared.aiKey else {
            // Pro-only feature; quietly no-op for free tier.
            return
        }

        isRunning = true
        defer { isRunning = false }

        // ── The run journal (plan §4) ────────────────────────────────
        // Every analysis run leaves a row, silences included. Preflight
        // rejections above never started an analysis and stay unjournaled.
        // The row is closed by its own ID — closing by non-unique contextID
        // let overlapping runs close each other with the wrong outcome.
        let journal = AppDelegate.shared?.screenAgentDelivery
        let runHandle = journal?.beginRun(
            contextID: ctx.id, trigger: "visitDwell",
            deadlineAt: Date().addingTimeInterval(ScreenAgentTimingPolicy.endToEndDeadline))
        ticket.journalID = runHandle
        var runOutcome = "abandoned"
        var runEvidence: [String] = []
        // Which rule sheet this run actually used. The row opens before the
        // model is asked, so this stays empty until the assistant reports back,
        // and empty means "not measured", never "the default one" (Codex).
        var runPromptVersion = ""
        // What the run cost, read off the assistant after it returns. Filled in
        // even when the run produced nothing — a run that ended before the
        // request is the cheapest there is and still worth counting.
        var runTally = ScreenAgentRunMetrics.Tally()
        defer {
            if let runHandle {
                journal?.completeRun(runID: runHandle, outcomeReason: runOutcome,
                                     evidenceRefs: runEvidence,
                                     promptVersion: runPromptVersion)
                journal?.recordMetrics(runID: runHandle, tally: runTally)
            }
        }

        // ── What this Mac already knows about this window ────────────
        // Read before the budget is spent: the visit on screen says where
        // "earlier" begins, and a window the user has since left has no start
        // to count from.
        guard let container = modelContainer,
              let visitStart = AppDelegate.shared?.screenContext.visitStartedAt(for: ctx.id) else {
            runOutcome = "visitGone"
            return
        }
        let pack = HintLocalLookup.lookup(in: ModelContext(container), appName: ctx.appName,
                                          windowTitle: ctx.windowTitle.isEmpty ? nil : ctx.windowTitle,
                                          visitStartedAt: visitStart)
        // D1 (owner, 2026-12-07): nothing on this Mac about this window → no request.
        // The visit is spent (the scheduler never runs a visit twice), the budget is not.
        guard !pack.isEmpty else {
            runOutcome = "noLocalContext"
            NSLog("[Proactive] nothing on this Mac about %@ — no model request", ctx.appName)
            return
        }
        NSLog("[Proactive] run start in %@: %d chars OCR, pack %d tasks / %d stated / %d inferred / %d earlier screens",
              ctx.appName, ctx.ocrText.count, pack.tasks.count, pack.stated.count,
              pack.inferred.count, pack.pastScreens.count)

        // ── LLM call (the actual filter) ─────────────────────────────
        // The run budget is spent here and nowhere else, right before the one
        // request it pays for. A refusal or a ledger that cannot be written
        // means no request (fail closed).
        do {
            try ticket.reserve()
        } catch {
            runOutcome = "budgetRefused"
            NSLog("[Proactive] run budget refused — no model request")
            return
        }
        let evaluation = await assistant.evaluate(
            appName: ctx.appName,
            windowTitle: ctx.windowTitle.isEmpty ? nil : ctx.windowTitle,
            ocr: ctx.ocrText,
            licenseKey: licenseKey,
            context: pack
        )
        let insight: ExtractedInsight? = evaluation?.insight
        runPromptVersion = evaluation?.promptVersion ?? ""
        runTally = assistant.tally
        NSLog("[Proactive] evaluated in %dms: model calls=%d, vision calls=%d, proposal=%d", runTally.totalMilliseconds, runTally.textModelCallCount, runTally.visionModelCallCount, insight == nil ? 0 : 1)

        guard let insight else {
            runOutcome = "noProposal"
            return
        }

        // ITER-066 — the director decides, not the producer. Everything above
        // this line proposes; nothing above it may interrupt the user.
        //
        // ITER-066 — production and the replay deck share this adapter, so a
        // fixture exercises the exact bridge a live insight crosses.
        // Codex P0 — the pack the model was shown is legitimate evidence.
        // Citing only the current screen silenced every insight resting on the
        // user's own records as "ungrounded": the claim was true, the runtime
        // had simply thrown away where it came from.
        // A claim is grounded on the screen as the model was shown it: the
        // title and the clipped text. Echo and contradiction checks below
        // still read the whole screen, because the user sees all of it.
        let shownScreen = InsightPrompts.shownScreen(
            windowTitle: ctx.windowTitle.isEmpty ? nil : ctx.windowTitle, ocr: ctx.ocrText)
        let (evidence, evidenceIDs) = ScreenAgentCandidateAdapter.evidence(
            contextID: ctx.id, ocrText: shownScreen, pack: pack)
        let candidate = ScreenAgentCandidateAdapter.candidate(from: insight, citing: evidenceIDs)
        var decision = ScreenAgentDirector.decide(
            candidates: [candidate],
            evidence: evidence,
            screenText: ctx.ocrText,
            recentHeadlines: recentDeliveredHeadlines(),
            rejectedSignatures: AppDelegate.shared?.screenAgentDelivery?
                .rejectedSignatures() ?? []
        )

        // ITER-069 — the one vision call, spent exactly where the spec says:
        // text produced a concrete claim that only eyes can verify. Consent is
        // read live, the frame must be the same generation, and the answer is
        // judged by the same director with nothing else relaxed.
        if case .silence(.needsVision) = decision,
           settings.screenAgentVisualConsent,
           let visionClient = AppDelegate.shared?.screenAgentVision {
            let outcome = await visionClient.analyzeCurrentFrame(
                contextID: ctx.id,
                visualConsentGranted: { AppSettings.shared.screenAgentVisualConsent },
                isStillCurrent: { [weak self] in
                    self?.purgeEpoch == epoch
                        && AppDelegate.shared?.screenContext.lastAcceptedContextID == ctx.id
                        // Codex P0 — master-off mid-flight kills the result.
                        // The third copy of "is it still on", and the one that
                        // mattered most: this gates whether a frame already sent
                        // to the cloud may be used. It read two toggles and not
                        // the permission, so revoking Screen Recording mid-call
                        // left the vision facts usable.
                        && self?.screenAgentIsOn == true
                },
                requestSent: { runTally.visionModelCallCount += 1 })
            if case .facts(let facts) = outcome, !facts.isEmpty {
            NSLog("[Proactive] vision answered with %d facts", facts.count)
                let (seeingEvidence, seeingIDs) = ScreenAgentCandidateAdapter.evidence(
                    contextID: ctx.id, ocrText: shownScreen, pack: pack, visualFacts: facts)
                var seeingCandidate = ScreenAgentCandidateAdapter.candidate(
                    from: insight, citing: seeingIDs)
                // Only the facts that are ABOUT the claim license it — an
                // unrelated observation must leave needsVision standing.
                seeingCandidate.visualEvidenceIDs = ScreenAgentCandidateAdapter
                    .supportingVisualIDs(
                        facts: facts,
                        claim: seeingCandidate.headline + " " + seeingCandidate.body)
                decision = ScreenAgentDirector.decide(
                    candidates: [seeingCandidate],
                    evidence: seeingEvidence,
                    screenText: ctx.ocrText,
                    recentHeadlines: recentDeliveredHeadlines(),
                    rejectedSignatures: AppDelegate.shared?.screenAgentDelivery?
                        .rejectedSignatures() ?? []
                )
            }
        }
        guard case .item(let directedHeadline, let directedBody, let citedIDs) = decision else {
            if case .silence(let reason) = decision {
                runOutcome = reason.rawValue
                NSLog("[Proactive] silent — %@", reason.rawValue)
                // Codex P0 — the assistant remembers an insight in its session
                // dedup the moment it returns it, so a director rejection also
                // blocked every retry of the same idea for the session. A
                // guard-level rejection is the director's verdict on THIS
                // attempt, not a fact about the idea; the user's own verdicts
                // (duplicate, userRejected) do stay remembered.
                switch reason {
                // semanticDuplicate is the reworded half of what `duplicate`
                // used to mean — the taxonomy split must not change WHICH
                // silences stay remembered (Codex caught the drift).
                case .duplicate, .semanticDuplicate, .userRejected: break
                default: assistant.retract(insight)
                }
            }
            return
        }

        // The director said item; the journal keeps what it cited, past the
        // run — the decision's evidence IDs used to be discarded here (Codex).
        runOutcome = "item"
        runEvidence = citedIDs

        // ITER-064A.9 — the screen rows this insight was derived from may have
        // been deleted while the model was thinking. Drop it rather than saving
        // a memory the user can no longer trace to any source.
        //
        // Stage 1.1 — and the same gate now covers the off switch, which this
        // guard did not. `storage.save` writes a UserMemory AND exports a
        // Markdown file into the user's Obsidian vault, both of them before
        // delivery is ever consulted; a run in flight when the user switched
        // the agent off was leaving all of that behind. Delivery asks the same
        // question through the same function.
        guard ScreenAgentDeliveryService.mayPersistScreenDerivedWork(
            featureEnabled: screenAgentIsOn,
            purgeIntact: epoch == purgeEpoch)
        else {
            runOutcome = epoch == purgeEpoch ? "featureOff" : "invalidated"
            // A run nobody may act on cites nothing: leaving the evidence here
            // would file citations under a decision that was thrown away.
            runEvidence = []
            NSLog("[Proactive] %@ mid-run — discarding insight, nothing persisted",
                  epoch == purgeEpoch ? "Screen Agent switched off" : "Screen history deleted")
            return
        }

        // ── Persist for cross-restart dedup ──────────────────────────
        await storage.save(insight, screenContextId: ctx.id)

        // ── Surface ──────────────────────────────────────────────────
        // ITER-067 — the comment is written down first and shown second. It
        // used to be pushed straight onto the stack with `onTap: nil`, so it
        // bypassed the quiet-hours and pacing every other notification
        // respects, clicking it did nothing, and nothing recorded that it had
        // ever happened.
        let titleText = directedHeadline
        let bodyText: String = (titleText == directedBody) ? "" : directedBody

        guard let delivery = AppDelegate.shared?.screenAgentDelivery else { return }
        // Visit-wiring step 5 — the card carries the visit it was born from.
        // These fields have sat nil/0 on every production item since V4.
        let visit = AppDelegate.shared?.screenContext.visitIdentity(for: ctx.id)
        let item = ScreenAgentItem(
            runID: runID,
            headline: titleText,
            body: bodyText,
            sourceApp: ctx.appName,
            sourceWindowTitle: ctx.windowTitle,
            capturedAt: ctx.timestamp,
            visitID: visit?.id,
            visitGeneration: visit?.generation ?? 0,
            evidenceContextIDs: [ctx.id]
        )

        let preflight = ScreenAgentDeliveryService.Preflight(
            // Codex P0 — the final gate re-checks everything that can be
            // withdrawn mid-run: the master capture toggle and the TCC
            // permission, not only the agent toggle.
            featureEnabled: screenAgentIsOn,
            isPaused: settings.screenAgentPaused,
            meetingInProgress: AppDelegate.shared?.meetingRecorder.isRecording ?? false,
            pauseDuringMeetings: true,
            // ITER-067 — the purge fence only proves history was not deleted.
            // The promise is narrower and more important: the user is still
            // looking at the screen this is about. `lastAcceptedContextID` is
            // whatever the capture path most recently committed, so a window
            // switch during the model call retires this run rather than
            // interrupting someone about a screen they left.
            visitIsStillCurrent: epoch == purgeEpoch
                && AppDelegate.shared?.screenContext.lastAcceptedContextID == ctx.id
                && Date().timeIntervalSince(ctx.timestamp)
                    <= ScreenAgentTimingPolicy.maxResultAgeSeconds,
            secondsSinceLastPresented: delivery.secondsSinceLastPresented,
            // ITER-070 — one plain-language choice governs this now.
            minimumSecondsBetween: (ScreenAgentPacing(rawValue: settings.screenAgentPacing)
                ?? .balanced).minimumSecondsBetween,
            popupSlotsFree: MWNotificationStack.shared.freeSlots,
            presentedLast24h: delivery.presentedInLast24h(),
            dailyLimit: (ScreenAgentPacing(rawValue: settings.screenAgentPacing) ?? .balanced).dailyLimit
        )

        guard let presented = delivery.deliver(item, preflight: preflight) else {
            // Suppressed or unsaved. A suppressed comment is still in the Inbox;
            // pacing is not advanced for something nobody saw.
            return
        }

        lastSurfaceAt = Date()
        let itemID = presented.id
        // The record says `presented` only once the card is actually on screen.
        defer { delivery.confirmPresented(itemID: itemID) }
        let noteID = UUID()
        let note = MWNotification(
            id: noteID,
            kind: .proactive,
            title: titleText,
            body: bodyText,
            onTap: { @MainActor in
                AppDelegate.shared?.screenAgentDelivery?
                    .recordInteraction(.opened, itemID: itemID)
                AppDelegate.shared?.openScreenAgentInbox(selecting: itemID)
                // Opening it is the end of the card's life on screen; leaving
                // it up invites repeated clicks that overwrite the record.
                MWNotificationStack.shared.dismiss(id: noteID, reason: .opened)
            },
            screenAgentItemID: itemID,
            // The card says which window this was read from, and the click
            // goes to the same place — the claim and its citation agree.
            sourceApp: presented.sourceApp,
            proactiveItems: nil
        )
        MWNotificationStack.shared.push(note)
        // DoD §8 — settled-context→card latency, measurable from the log:
        // grep "latency=" and compute the percentile instead of guessing.
        NSLog("[Proactive] ✅ surfaced insight in %@ (%d chars, item %@, latency=%.1fs)",
              ctx.appName, insight.body.count, itemID.uuidString,
              Date().timeIntervalSince(ctx.timestamp))
    }

    /// Headlines the user was actually shown recently. Rewording an idea does
    /// not make it new, and the old edit-distance dedup only caught it when the
    /// words barely changed.
    private func recentDeliveredHeadlines(limit: Int = 20) -> [String] {
        AppDelegate.shared?.screenAgentDelivery?
            .recentItems(limit: limit)
            .map(\.headline) ?? []
    }

    // MARK: - App gating

    private func isBlacklisted(appName: String) -> Bool {
        let list = settings.proactiveBlacklist
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let lowered = appName.lowercased()
        return list.contains { !$0.isEmpty && lowered.contains($0) }
    }
}
