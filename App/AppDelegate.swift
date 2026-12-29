import AppKit
import Combine
import EventKit
import Foundation
import MetaWhispTrackerKit
import Sparkle
import SwiftData
import SwiftUI
import os

/// Manages the status bar item and popover.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private static let logger = Logger(subsystem: "com.metawhisp.app", category: "AppDelegate")

    /// SwiftUI's `@NSApplicationDelegateAdaptor` sets this instance as `NSApp.delegate`,
    /// but runtime `as? AppDelegate` casts from views can fail (NSApp.delegate is typed as
    /// the Obj-C `NSApplicationDelegate` protocol). Views use `AppDelegate.shared` instead.
    static private(set) weak var shared: AppDelegate?

    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var eventMonitor: Any?
    /// KVO subscription on `NSApp.effectiveAppearance` — fires when macOS flips
    /// system Light/Dark (Sunset/Sunrise auto-switch, Control Centre toggle, or
    /// `defaults write -g AppleInterfaceStyle`). We use it to push the new
    /// appearance to the popover + every open window so SwiftUI views inside
    /// re-resolve `Color.primary`, `MW.bg`, `MW.textPrimary`, etc. against the
    /// current scheme. Without this observer NSPopover and detached NSWindows
    /// cache their effectiveAppearance at creation time, leading to the
    /// black-on-black symptom in the menu-bar popover and History window when
    /// the system flips theme while the app is running. Owner-layer fix —
    /// individual views stay untouched. spec://feedback#theme-propagation.
    private var appearanceObservation: NSKeyValueObservation?

    // Services
    /// Top-level mic capture — used by dictation (Right ⌘ short tap) and
    /// voice question (long-press). Records the input alone, not through an
    /// AVAudioEngine: a Bluetooth headset switching to its call profile reset
    /// the engine in a loop that recorded nothing (see `InputOnlyCapture`).
    let recorder = AudioRecordingService()
    let systemAudioCapture = SystemAudioCaptureService()
    /// Dedicated mic capture for meeting recording. SEPARATE instance from
    /// `recorder` — sharing one AudioRecordingService caused 3 cascading bugs:
    /// (a) voice-question received the WHOLE meeting buffer (15 min, ~950s);
    /// (b) `recorder.stop()` on voice-question release killed the AVAudioEngine,
    ///     so the meeting captured 0 mic samples for the rest of the call;
    /// (c) MeetingCoach repeatedly asked "Turn on microphone" because the mic
    ///     literally went silent mid-meeting after the user did a voice question.
    /// Each AudioRecordingService owns its own capture of the input — several
    /// clients of one input device coexist fine.
    private let meetingMic = AudioRecordingService()
    /// The onboarding practice's own microphone (C6), kept by the app so the
    /// next practice records on the same one.
    private lazy var practiceMic = AudioRecordingService()
    /// Captures mic + system audio in parallel for meeting recording.
    lazy var meetingRecorder = MeetingRecorder(mic: meetingMic, systemAudio: systemAudioCapture)
    var whisperEngine: WhisperKitEngine?
    let textInserter = TextInsertionService()
    let soundService = SoundService()
    let hotkeyService = HotkeyService()
    let layoutSwitchController = LayoutSwitchController()
    let layoutFixFeedback = LayoutFixFeedbackController()
#if DEBUG
    /// I0-only, started exclusively with `--layout-fix-event-tap-probe`.
    private var layoutFixEventTapProbe: GlobalInputEventTapProbe?
#endif
    let modelManager = ModelManagerService()
    /// C5 — readiness from the engine in use, and the quick start when the onboarding opens.
    private(set) lazy var modelPreparer = ModelPreparer(modelManager: modelManager, coordinator: coordinator)
    let historyService = HistoryService()
    let screenContext = ScreenContextService()
    /// ITER-075 step 0, US-0.3 — Accessibility and Screen Recording, watched
    /// for the life of the app.
    let permissionMonitor = PermissionMonitor(needsScreenRecording: {
        AppSettings.shared.screenContextOn || AppSettings.shared.meetingsOn
    })
    /// Set once screen context is configured and wired at launch. A Screen
    /// Recording grant before that is left to the launch start's own check.
    private var screenContextWired = false
    let adviceService = AdviceService()
    let memoryExtractor = MemoryExtractor()
    let taskExtractor = TaskExtractor()
    let chatService = ChatService()
    let conversationGrouper = ConversationGrouper()
    let structuredGenerator = StructuredGenerator()
    let embeddingService = EmbeddingService()
    let projectAggregator = ProjectAggregator()
    /// FEAT-0006 — the local socket Claude Code / Codex reach the task tracker through (`metawhisp-cli`).
    private var trackerSocket: TrackerSocketServer?
    let chatToolExecutor = ChatToolExecutor()
    let proactiveContextService = ProactiveContextService()

    /// ITER-067 — the only thing allowed to put a Screen Agent comment on
    /// screen, and the only place its lifecycle is recorded. Built once the
    /// store is available.
    private(set) var screenAgentDelivery: ScreenAgentDeliveryService?

    /// ITER-069 — the vision boundary: injected production transport, frame
    /// cache owned by capture, one call per run.
    private(set) var screenAgentVision: ScreenAgentVisionClient?

    /// Open the Inbox on a specific comment. Wired in ITER-068 to the MetaChat
    /// surface; for now it brings the window forward so a clicked card leads
    /// somewhere instead of vanishing.
    @MainActor
    func openScreenAgentInbox(selecting itemID: UUID? = nil) {
        pendingScreenAgentItemID = itemID
        openMainWindow(tab: .chat)
        // The window and the pane may both already be where we want them, in
        // which case nothing would otherwise redraw.
        NotificationCenter.default.post(name: .screenAgentShowInboxPane, object: nil)
        if let itemID {
            NotificationCenter.default.post(name: .screenAgentOpenItem, object: itemID)
        }
        // Looking at the Inbox is what makes the waiting comments no longer
        // waiting. The mark is the whole clearing mechanism — the journal rows
        // themselves are history and are not rewritten.
        AppSettings.shared.screenAgentInboxLastOpenedAt = Date().timeIntervalSince1970
        NSLog("[ScreenAgentInbox] inbox opened — target=%@", itemID == nil ? "list" : "one item")
        NSLog("[MetaWhisp] Screen Agent inbox opened (selecting item=%d)", itemID == nil ? 0 : 1)
        refreshScreenAgentBadge()
    }

    /// ⌘⌥O, and the unread count beside the menu bar icon.
    private var screenAgentInboxHotkey: ScreenAgentInboxHotkey?

    @MainActor
    func setUpScreenAgentInboxShortcut() {
        let hotkey = ScreenAgentInboxHotkey { [weak self] in
            self?.openScreenAgentInbox()
        }
        if AppSettings.shared.globalInputEnabled { hotkey.register() }
        screenAgentInboxHotkey = hotkey
        refreshScreenAgentBadge()
    }

    /// The count rides beside the icon as a short digit string. HIG is blunt
    /// about long menu bar titles — on Tahoe they push neighbouring items, and
    /// our own, off the screen — so it stays one or two characters and
    /// disappears entirely at zero.
    @MainActor
    func refreshScreenAgentBadge() {
        guard let button = statusItem?.button else { return }
        let since = Date(timeIntervalSince1970: AppSettings.shared.screenAgentInboxLastOpenedAt)
        let count = screenAgentDelivery?.unreadCount(since: since) ?? 0
        NSLog("[ScreenAgentInbox] badge — %d comment(s) waiting, inbox last opened %@", count, AppSettings.shared.screenAgentInboxLastOpenedAt > 0 ? String(format: "%.0f min ago", Date().timeIntervalSince(since) / 60) : "never")
        NSLog("[MetaWhisp] Screen Agent badge: %d waiting (mark %.0fh ago)", count, Date().timeIntervalSince(since) / 3600)
        guard count > 0 else {
            button.attributedTitle = NSAttributedString(string: "")
            button.toolTip = nil
            return
        }
        let text = count > 9 ? "9+" : String(count)
        button.attributedTitle = NSAttributedString(
            string: " \(text)",
            attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor.labelColor
            ])
        button.toolTip = "\(count) comment\(count == 1 ? "" : "s") waiting — ⌘⌥O"
    }

    /// The comment a click asked to open, read by the Inbox when it appears.
    private(set) var pendingScreenAgentItemID: UUID?

    /// ITER-076 I-11 — the MetaChat message an errand card asked to show,
    /// read by MetaChat when it appears.
    private var pendingChatMessageID: UUID?

    /// An errand card's [Open in MetaChat]: MetaChat, at the errand's result —
    /// or at its latest message when this session holds none for the errand.
    @MainActor
    func openErrandResult(_ errand: UUID) {
        let message = chatService.resultMessage(of: errand)
        pendingChatMessageID = message
        openMainWindow(tab: .chat)
        NotificationCenter.default.post(name: .screenAgentShowChatPane, object: nil)
        if let message {
            NotificationCenter.default.post(name: .metaChatShowMessage, object: message)
        }
        NSLog("[ErrandCards] MetaChat opened — target=%@", message == nil ? "latest" : "the errand's result")
    }

    @MainActor
    func consumePendingChatMessage() -> UUID? {
        defer { pendingChatMessageID = nil }
        return pendingChatMessageID
    }

    /// ITER-072 — what the Screen Agent is doing, assembled from the pieces
    /// that decide it. The feature's normal state is silence, so without this
    /// a broken one and a working one look identical.
    @MainActor
    func screenAgentHealth() -> ScreenAgentHealth {
        let settings = AppSettings.shared
        let policy = ScreenContextPolicy.effective(
            alwaysExcluded: [],
            mode: settings.screenContextMode,
            appList: settings.screenContextAppList
        )
        let frontApp = NSWorkspace.shared.frontmostApplication
        let appName = frontApp?.localizedName
        let allowed = ScreenContextPolicy.isCaptureAllowed(
            appName: appName ?? "",
            bundleID: frontApp?.bundleIdentifier ?? "",
            blacklist: policy.blacklist,
            whitelist: policy.whitelist
        )
        // Stage 2.1-ter — the status line reads the same rule the polling loop
        // obeys. Without this it says "Watching Claude" while the loop is
        // skipping it, which is the status line lying in the one place it
        // exists to stop happening.
        let skippedAsAssistant = allowed && !ScreenContextPolicy.isAmbientCaptureAllowed(
            appName: appName ?? "",
            bundleID: frontApp?.bundleIdentifier ?? "",
            blacklist: policy.blacklist,
            whitelist: policy.whitelist,
            defaultExcluded: ScreenContextPolicy.assistantWindows
        )
        return ScreenAgentHealth.evaluate(
            featureEnabled: settings.proactiveEnabled && settings.screenContextOn,
            paused: settings.screenAgentPaused,
            hasPermission: CGPreflightScreenCaptureAccess(),
            allowlistIsActiveAndEmpty: policy.whitelist?.isEmpty == true,
            currentAppAllowed: allowed,
            currentAppIsAssistant: skippedAsAssistant,
            currentApp: appName,
            captureOutcome: screenContext.lastCaptureOutcome
        )
    }

    @MainActor
    func consumePendingScreenAgentItem() -> UUID? {
        defer { pendingScreenAgentItemID = nil }
        return pendingScreenAgentItemID
    }
    /// ITER-027 — produces ONE actionable insight per evaluation tick
    /// (replaces cosine-retrieval list of related conversations). Wired
    /// into `proactiveContextService` so the existing `onNewContext` hook
    /// fires it under the same gates (composing app, OCR ≥ 80 chars, …).
    let insightAssistantService = InsightAssistantService()
    let liveMeetingAdvisor = LiveMeetingAdvisor()
    let dailySummaryService = DailySummaryService()
    let weeklyPatternDetector = WeeklyPatternDetector()
    let screenExtractor = ScreenExtractor()
    /// Realtime per-window task detector — reference-pattern proactive assistant (ITER-006).
    let realtimeScreenReactor = RealtimeScreenReactor()
    let fileIndexer = FileIndexerService()
    let fileMemoryExtractor = FileMemoryExtractor()
    let appleNotesReader = AppleNotesReaderService()
    let obsidianSync = ObsidianSyncService()
    /// ITER-035 v2 (2026-05-12) — replaces `obsidianSync` (Journal.md) and
    /// `MeetingObsidianWriter` (flat Meetings/) with a date-first folder layout
    /// + project-first memories + two-way task delete. Old services remain in
    /// the codebase for legacy data; new exports go through this one.
    let obsidianExporter = ObsidianExporter()
    let calendarReader = CalendarReaderService()
    let ttsService = TTSService()
    let floatingVoiceWindow = FloatingVoiceWindowController()
    /// Meeting Copilot overlay controller (ITER-019.2). Subscribes to
    /// `MeetingCoachState.shared.$isVisible` at init and shows/hides the
    /// floating panel automatically — no further wiring needed.
    let meetingCoachWindow = MeetingCoachWindowController()
    /// Per-meeting Recap popup controller (2026-04-29). Subscribes to
    /// `MeetingRecapState.shared.$isVisible` at init.
    let meetingRecapWindow = MeetingRecapWindowController()
    /// In-app notification stack — replaces both macOS-native UN banners and
    /// the standalone ProactiveChip window. Single Liquid Glass design, max
    /// 4 cards, top-right. Auto-shows when items appear, hides when empty.
    let notificationStackController = MWNotificationStackController()
    var coordinator: TranscriptionCoordinator!
    let overlay = RecordingOverlayController()
    let mainWindow = MainWindowController()
    let onboardingWindow = OnboardingWindowController()
    /// ITER-085 — the Target window: once after the update, and from Settings for a Free user's tap on Target.
    let targetIntroWindow = TargetIntroWindowController()
    /// Checks every 5 s, from launch, whether the Target window may show (`TargetIntro.gate`); gone once it showed or never will.
    private var targetIntroCheck: Timer?
    var selectionTranslator: SelectionTranslator!
    var updaterController: SPUStandardUpdaterController!
    /// Sparkle's delegate: an install waits for a running errand (ITER-076 stage 9d, № 209). The controller holds
    /// it weakly; the app holds it.
    private var updateGate: UpdateGate!
    /// The disclosure before the first errand (ITER-076 stage 8b).
    private var agentDisclosure: AgentDisclosureController?
    private var cancellables = Set<AnyCancellable>()
    /// ITER-075 step 0, US-0.2 — what the app is busy with, for the install script.
    private lazy var leaseTracker = ActivityLeaseTracker(
        pid: ProcessInfo.processInfo.processIdentifier,
        executable: Bundle.main.executablePath ?? CommandLine.arguments[0],
        write: { try ActivityLease.write($0, to: ActivityLease.fileURL(in: AppIdentity.current.supportDirectory)) })
    /// C6 — one owner of microphone capture: the onboarding practice against
    /// dictation and meetings, judged from what the lease knows.
    private(set) lazy var captureArbiter = CaptureArbiter(busyElsewhere: { [unowned self] in
        let state = leaseTracker.current
        return state == .recording || state == .transcribing
    })
    /// A kill (what install scripts send) goes through the normal quit.
    private var sigtermSource: DispatchSourceSignal?
    private var quitRequested = false
    /// ITER-053.1 — 12h repeating screen-history retention prune.
    private var screenRetentionTimer: Timer?

    // Call auto-detection state (ITER-002). Tracks whether the currently-active
    // recording was started by auto-detect — only then do we auto-stop on call end.
    private var autoRecordCountdownTask: Task<Void, Never>?

    /// Single source of truth for the active call session detected via window
    /// title. Replaces the old `lastCallContext` / `didAutoStartRecording`
    /// scatter. Lifecycle in `CallSessionMachine`.
    var currentCallSession: CallSession?
    private var didAutoStartRecording = false
    /// Debounce for callEnded: when callContext flips to nil, wait this long
    /// before actually firing stop. Cancelled if callContext returns. Avoids
    /// premature stops on a brief tab-switch while still catching real call
    /// ends. Default 60s — see `armCallEndedDebounce`.
    private var callEndedDebounceTask: Task<Void, Never>?
    /// ITER-034 (2026-05-08) — calendar-end-aware auto-stop. When a
    /// recording starts via `.calendarReady(name, eventID)`, we schedule a
    /// task to fire at `EKEvent.endDate + grace` and run
    /// `CalendarEndStopDecision.evaluate(...)`. Outcomes: stop now, notify
    /// + extend, or hard stop after too many notifies. Cleared on
    /// `stopMeetingRecording`. Replaces the never-implemented earlier slot.
    private var calendarHardStopTask: Task<Void, Never>?
    /// Counter for uncertain rounds (`notifyAndExtend` and
    /// `extendWithoutCard`). Reset on each new recording.
    private var calendarEndNotifyAttempts: Int = 0
    /// Whether this recording already showed the «still recording» card —
    /// it is shown at most once (2026-10-20: six that day, one every five
    /// minutes, none tapped). Reset on each new recording.
    private var calendarEndOverrunCardShown = false
    /// ITER-035-followup (2026-05-12) — per-app cooldown for the «CALL DETECTED»
    /// notification card. The underlying `CallSessionMachine` already de-dupes
    /// while the session is alive, but it clears the session after the 180s
    /// nil-debounce — so if the user tab-switches off the meeting tab for
    /// > 3 min during a long call (very common), the next time they tab back
    /// the system treats it as a fresh call and fires the card again. The
    /// user reported this UX as «card вылезает каждый раз когда переключаю
    /// экран на протяжении созвона». This map enforces a 30-min cooldown on
    /// the card itself — independent of session-machine state.
    /// Key: callName ("Google Meet" etc). Value: timestamp of last card fired.
    private var lastCallCardFiredAt: [String: Date] = [:]
    /// Fast 1-sec polling loop for `MeetingAutoStartGate`. Samples frontmost
    /// window state, audio level, calendar events; feeds to gate; on
    /// `.fallbackReady` / `.calendarReady` runs the countdown + audio-sniff
    /// → start recording flow. Runs only when no recording is active.
    /// spec://iterations/ITER-026-v2-meeting-auto-start
    private var meetingAutoStartTickTask: Task<Void, Never>?
    /// True while the 5-sec countdown plashka is up. Prevents the fast tick
    /// loop from re-firing the gate while a countdown is already running.
    private var meetingCountdownInFlight = false
    /// TASK-46 — the call apps' audio, heard every tick of the meeting loop, and
    /// the call of the recording the app started: a move to another call ends
    /// the recording (owner D1), and its end rules ask whether its call is on.
    private var callWatch = RecordingCallWatch(audioSupported: CallMicHolders.supported)
    /// ITER-083 — the recording running now: how it started, its name, its
    /// calendar occurrence (calendar starts and starts the screen matched to an
    /// event, TASK-46 D4) and its start. Its occurrence key is what the
    /// calendar-end check compares against. A stop hands a frozen copy to the
    /// save and clears this, so the next recording can never rename the one
    /// still being transcribed — the two fields this replaces were read at
    /// save time, after the next start had overwritten them.
    private var currentRecording: RecordingContext?
    /// ITER-083 — stopped recordings whose transcript is still being made,
    /// by stop. With `currentRecording` they are what the settling sweep must
    /// not settle past: one of them may be the continuation of a meeting.
    private var meetingSavesInFlight: [UUID: RecordingContext] = [:]

    /// The recordings that may still join a settling meeting.
    private var meetingRecordingsInFlight: [RecordingContext] {
        Array(meetingSavesInFlight.values) + (currentRecording.map { [$0] } ?? [])
    }

    /// The links macOS hands the app, held until the launch can act on them (`LinkInbox`).
    let linkInbox = LinkInbox()

    func applicationWillFinishLaunching(_ notification: Notification) {
        // A sign-in link that opens the app is delivered while it launches,
        // before applicationDidFinishLaunching, and one with no handler yet is
        // lost (Codex, 1.4.0 review): the handler is registered here, as the
        // launch begins, and the inbox holds the link until the app can act.
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleURLEvent(_:withReply:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self
        FileLogger.setup()
        handleSIGTERMAsQuit()
        NSLog("[AppIdentity] %@ — bundle %@, data in %@, keychain service %@",
              AppIdentity.current.flavor == .production ? "production" : "dev",
              Bundle.main.bundleIdentifier ?? "none",
              AppIdentity.current.supportDirectory.path,
              AppIdentity.current.keychainService)

        // PRD P1 15 — run from the disk image or Downloads: "Move MetaWhisp to
        // Applications?" before anything else, so no permission goes to this
        // copy. A move ends this launch; the moved copy opens on its own. A
        // launch a link opened is not asked — the move would end it with the
        // link — a later launch is.
        if ApplicationsMove.offerAtLaunch(openedByLink: { [linkInbox] in linkInbox.openedByLink }) { return }

        // ITER-055 — black box for the recurring "throws me to another screen /
        // Space" bug. Log every Space switch with the frontmost app + cursor
        // screen so a repro shows whether OUR window ops caused the jump. Paired
        // with MainWindowController's [SpaceTrace] placement logs.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { _ in
            let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
            let mouse = NSEvent.mouseLocation
            let mouseScreen = NSScreen.screens.firstIndex { NSMouseInRect(mouse, $0.frame, false) }
            NSLog("[SpaceTrace] activeSpaceDidChange — frontmost=%@ cursorScreen=%@",
                  front, mouseScreen.map(String.init) ?? "?")
            // The observer used to only watch. A window left visible on the
            // Space the user just left is what the next activation drags them
            // back to (2026-09-08).
            Self.shared?.mainWindow.unbindIfLeftBehind()
        }

        // Apply saved theme
        MW.applyTheme(AppSettings.shared.appTheme)
        // ITER-087 — an existing user who never chose an accent keeps the Mono they were on; a new one gets Mint.
        AppSettings.keepExistingUsersAccent()

        // Re-read launch-at-login status. The user could have flipped the
        // registration from System Settings → General → Login Items while the
        // app was off; reading here ensures the Settings toggle reflects
        // reality on first open of this session.
        LaunchAtLoginManager.shared.updateStatus()

        // Single-instance guard: if another MetaWhisp is already running, activate it and quit
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "com.metawhisp.app")
        if runningApps.count > 1 {
            // Another instance is running — activate it and terminate ourselves
            for app in runningApps where app != NSRunningApplication.current {
                app.activate()
            }
            NSLog("[MetaWhisp] Another instance already running, quitting")
            NSApp.terminate(nil)
            return
        }

#if DEBUG
        startLayoutFixEventTapProbeIfRequested()
#endif

        // AUD-024 — one-time migration of secrets from the legacy plaintext
        // `.secrets` file into the Keychain. Runs in the signed app (valid
        // Keychain ACLs) and only after the single-instance guard, so two
        // instances never race on the file. No-op once already migrated.
        KeychainHelper.migrateLegacySecretsIfNeeded()

        // Sparkle auto-updater
        updateGate = UpdateGate(service: AgentService.shared)
        updaterController = SPUStandardUpdaterController(startingUpdater: AppIdentity.current.updatesItself,
                                                         updaterDelegate: updateGate, userDriverDelegate: nil)
        NSLog("[MetaWhisp] Sparkle %@ — v%@ (build %@), autoCheck=%@, lastCheck=%@", AppIdentity.current.updatesItself ? "started" : "off (not the owner's app)", Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?", Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?", updaterController.updater.automaticallyChecksForUpdates ? "on" : "off", updaterController.updater.lastUpdateCheckDate.map { String(format: "%.1fh ago", Date().timeIntervalSince($0) / 3600) } ?? "never")

        NSLog("[MetaWhisp] Launched")

        // macOS 26 Tahoe — disable window-state restoration. The Tahoe
        // saved-window-state apparatus caches NSWindow Auto Layout
        // constraints across launches and replays them on next start. If
        // the previous session ended mid-NSISEngine-recursion (a SwiftUI
        // view with constraint cycle, common on macOS 26's stricter
        // layout engine), restoration re-creates the broken state and
        // crashes again on every relaunch — even after a code fix
        // (user-reported loop 2026-05-19, the `open` command kept
        // re-poisoning the freshly-built process). Disabling restoration
        // forces a clean layout on every launch.
        UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")

        // ITER-039 — pre-warm MLX/Metal on the MAIN thread at launch.
        // First MLX call has main-thread affinity (Metal context init).
        // Without this, later `MLXArray.zeros([1])` on a background GCD
        // thread inside `LocalLLMService.buildModelSync` SIGKILLs the
        // process before any traps fire. We pay ~10 ms here once vs
        // crash-on-activate every time.
        LocalLLMService.prewarmMLX()

        // ITER-039 — auto-load re-enabled 2026-05-22 after rooting out
        // the 35 GB MLX memory blow-up from earlier (commit 656de4a).
        //
        // Real root cause (was hidden behind "looks like a leak"):
        // mlx-swift defaults `Memory.cacheLimit` to `Memory.memoryLimit`,
        // which on 64 GB Macs is effectively unbounded. MLX's buffer
        // reuse only matches IDENTICAL shapes — our Insight/Reactor/
        // Extractor calls fire with varied prompt sizes (3426, 3607,
        // 2768, 3582, …), so every prefill spawns fresh-sized arenas
        // that pile into the "recently used" pool without ever being
        // reclaimed. Six back-to-back generations accreted ~35 GB.
        //
        // Fix in `LocalLLMService.prewarmMLX` + `runGenerationSync`:
        //   - `Memory.cacheLimit = 512 MB`  (bounded reuse pool)
        //   - `Memory.memoryLimit = 6 GB`   (hard ceiling)
        //   - `Memory.clearCache()` at the end of every generation
        //   - Memory snapshot logged per generation: `[ITER-039 mem] …`
        //
        // loadModel itself was already on a `DispatchQueue.global(qos:
        // .userInitiated)` thread (since 2026-05-13), so main thread
        // is not blocked. The auto-load completes ~12 s after launch
        // and any service that sees `isReady = true` will use local
        // Phi-4 instead of the cloud path.
        if AppSettings.shared.localLLMEnabled,
           !AppSettings.shared.localLLMActiveModelID.isEmpty {
            let modelID = AppSettings.shared.localLLMActiveModelID
            NSLog("[ITER-039] auto-loading %@ in background…", modelID)
            Task { @MainActor in
                do {
                    try await LocalLLMService.shared.loadModel(id: modelID)
                    NSLog("[ITER-039] ✅ auto-load complete — local LLM is now the priority generator")
                } catch {
                    NSLog("[ITER-039] ❌ auto-load failed: %@ — falling back to cloud", error.localizedDescription)
                }
            }
        }

        // ITER-051 F1.8 — whenever a local model BECOMES ready (startup
        // auto-load ~12 s in, the Settings toggle, or «Load now»), re-drain
        // the extraction queues. The startup backfill runs before the load
        // finishes, so for local-only users every queued conversation came
        // back `.retryLater` and then sat until the NEXT conversation close.
        // Both drains self-guard (store health, feature toggles, queue empty).
        LocalLLMService.shared.$isReady
            .removeDuplicates()
            .filter { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                NSLog("[ITER-051] local model ready — re-draining extraction queues")
                self.memoryExtractor.backfillPending()
                self.taskExtractor.backfillPending()
                // ITER-075 step 1 (1.5) — and the summaries of this session's
                // conversations that waited for it.
                Task { await self.structuredGenerator.drainQueue() }
            }
            .store(in: &cancellables)

        // ITER-075 step 1 (1.5) — cloud LLM access ready (at launch, Pro turned
        // on, a key entered or changed, another provider picked) releases the
        // summaries that wait for it; they used to wait for the next
        // conversation to close, or the next launch. The extraction queues keep
        // their own triggers: they count a refused key as a failure, and a key
        // is saved on every keystroke.
        CloudAccessTrigger.publisher(
            changes: Publishers.Merge(LicenseService.shared.$isPro.map { _ in () },
                                      AppSettings.shared.objectWillChange).eraseToAnyPublisher(),
            setup: { [weak self] in self?.structuredGenerator.cloudAccessSetup })
            .sink { [weak self] _ in
                guard let self else { return }
                NSLog("[ITER-075] cloud LLM access ready — draining the summary queue")
                Task { await self.structuredGenerator.drainQueue() }
            }
            .store(in: &cancellables)

        // Sign-in links (metawhisp://auth?token=...): the handler has held them
        // since the launch began (applicationWillFinishLaunching); from here on
        // the app acts on them — those held first, in order, then each as it
        // comes. Here is where the handler used to be registered: after the
        // keychain migration and the licence's first read.
        linkInbox.open { [weak self] url in self?.handle(link: url) }

        coordinator = TranscriptionCoordinator(
            recorder: recorder,
            whisperEngine: nil,
            textInserter: textInserter,
            soundService: soundService,
            settings: AppSettings.shared
        )
        coordinator.historyService = historyService
        let textProcessor = TextProcessor()
        coordinator.textProcessor = textProcessor
        // ITER-075 step 0, US-0.2 — the lease follows the recorder and the
        // dictation stage. @Published emits before the property changes, so the
        // emitted values are used, never the properties themselves.
        Publishers.CombineLatest3(meetingRecorder.$isRecording, meetingRecorder.$isStarting, coordinator.$stage)
            .sink { [weak self] isRecording, isStarting, stage in
                self?.leaseTracker.recorderAndDictation(isRecording: isRecording, isStarting: isStarting, stage: stage)
            }
            .store(in: &cancellables)
        // ITER-076 B1 — an errand keeps the lease busy, so a swap never quits the app mid-errand.
        AgentService.shared.$errandRunning
            .sink { [weak self] running in self?.leaseTracker.errand(isRunning: running) }
            .store(in: &cancellables)
        // C6 — the practice is part of the one lease, and a dictation or a
        // meeting that ends lets a waiting practice in. Dictation and meetings
        // each ask the arbiter before they start, and each clears its own
        // refusal line when capture comes back.
        leaseTracker.onChange = { [weak self] in self?.captureArbiter.recheck() }
        captureArbiter.onPracticeBusy = { [weak self] busy in self?.leaseTracker.practice(isBusy: busy) }
        coordinator.captureArbiter = captureArbiter
        meetingRecorder.captureArbiter = captureArbiter
        let corrections = CorrectionDictionary.shared
        coordinator.correctionDictionary = corrections
        coordinator.correctionMonitor = CorrectionMonitor(dictionary: corrections)
        // Memory + task triggers on transcription.
        // AdviceService reference kept for backward compat (existing AdviceItem records shown in UI),
        // but periodic advice generation is disabled — replaced by TaskExtractor (spec://BACKLOG#B1).
        coordinator.adviceService = adviceService
        coordinator.memoryExtractor = memoryExtractor
        coordinator.taskExtractor = taskExtractor
        coordinator.conversationGrouper = conversationGrouper
        coordinator.chatService = chatService
        // ITER-035 v2: each saved dictation triggers a markdown export.
        coordinator.obsidianExporter = obsidianExporter
        chatService.ttsService = ttsService
        selectionTranslator = SelectionTranslator(
            textProcessor: textProcessor,
            soundService: soundService,
            overlay: overlay
        )

        // Create popover — .applicationDefined so clicks inside don't close it
        let popover = NSPopover()
        popover.contentSize = NSSize(width: 300, height: 300)
        popover.behavior = .applicationDefined
        popover.delegate = self
        // Pin popover's appearance to NSApp.effectiveAppearance at creation
        // and re-pin on every system theme change (see appearanceObservation
        // setup below). NSPopover otherwise caches `.aqua` from the menu-bar
        // status item and never re-evaluates → SwiftUI Color.primary inside
        // the popover stays light while the popover background goes dark
        // → unreadable black-on-black labels.
        popover.appearance = NSApp.effectiveAppearance
        popover.contentViewController = NSHostingController(
            rootView: PopoverRootView(
                coordinator: coordinator,
                recorder: recorder,
                meetingRecorder: meetingRecorder,
                screenContext: screenContext,
                dailySummary: dailySummaryService,
                closePopover: { [weak self] in self?.closePopover() },
                openMainWindow: { [weak self] in self?.openMainWindow() },
                onMeetingToggle: { [weak self] in self?.toggleMeetingRecording() }
            )
        )
        self.popover = popover

        // Observe system Light/Dark flips and propagate to popover + all
        // currently-open windows. Using KVO on `effectiveAppearance` (not the
        // legacy `NSWorkspace.didChangeColorSchemeNotification`) — KVO fires
        // for every transition: system auto Sunset/Sunrise, Control-Centre
        // toggle, manual `defaults write`, and the case where the user
        // overrides app theme via Settings. The resulting refresh is
        // idempotent — setting `appearance` to the value it already has is
        // a no-op for AppKit. Captures `self` weakly so `applicationWillTerminate`
        // doesn't need to invalidate the observation explicitly.
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            // KVO fires on whichever queue the change happened on. AppKit
            // appearance changes always come from the main thread already,
            // but Task @MainActor guarantees it for Swift 6 strict concurrency.
            Task { @MainActor [weak self] in
                guard let self else { return }
                let appearance = NSApp.effectiveAppearance
                self.popover?.appearance = appearance
                for window in NSApp.windows {
                    // Skip windows that explicitly opted out by setting
                    // their own `appearance` (none currently do — but if
                    // a future view needs a permanent override, it can
                    // pin its window.appearance and we leave it alone here).
                    // Detection: if window.appearance is non-nil AND
                    // different from NSApp.effectiveAppearance, the view
                    // chose that override on purpose. Today no view does
                    // this — DictionaryView pins via SwiftUI .colorScheme,
                    // not NSWindow.appearance — so unconditional sync is safe.
                    window.appearance = appearance
                }
            }
        }

        // Status bar item
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = Self.createMWMenuBarIcon()
            button.action = #selector(togglePopover)
            button.target = self
            button.imagePosition = .imageLeading  // the unread count sits after it
        }
        setUpScreenAgentInboxShortcut()

        // Bind floating overlay to coordinator stage + audio levels
        overlay.bind(to: coordinator, recorder: recorder)

        // Setup services async
        Task {
            await setupServices()
        }

        // Show onboarding ONLY on first launch. After onboarding, app
        // starts silently in the menubar — no auto-open of the main window.
        //
        // **Why we removed auto-open** (2026-05-13, user-reported repeatedly):
        // calling `openMainWindow()` here triggered `setActivationPolicy(.regular)`
        // + `makeKeyAndOrderFront`, which macOS handled by either dragging
        // the user across Spaces to wherever the previous window frame was
        // remembered, OR popping the user out of someone else's fullscreen
        // to an empty Desktop Space to render our window. Either way the
        // user-visible symptom was «через несколько секунд после апдейта
        // приложение кидает в другой экран». User now opens the main
        // window explicitly via the menubar icon → Settings/Dashboard/etc.
        if !AppSettings.shared.hasCompletedOnboarding {
            showOnboarding()
        }
        scheduleTargetIntro()
        watchForTargetAfterPayment()

        // Menu bar icon stays MW logo — no state changes needed
        // (the floating pill overlay shows state instead)

        // Watch the engine IN USE (A4) to load/unload WhisperKit dynamically:
        // the user's choice, and — with cloud chosen — Pro or a key of the
        // user's own coming or going, which decide whether cloud can be used.
        var lastUsesCloud = coordinator.usesCloud
        var lastSelectedModel = AppSettings.shared.selectedModel
        Publishers.Merge4(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).map { _ in () },
                          LicenseService.shared.$hasCloudDictation.map { _ in () },
                          LicenseService.shared.$licenseKey.map { _ in () },
                          AppSettings.shared.objectWillChange.map { _ in () })
            // Pro and the keys publish before they change: read after.
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let usesCloud = self.coordinator.usesCloud
                // FREE-7 (beyond onboarding): selecting a different downloaded
                // model in Settings must reload the engine — otherwise dictation
                // keeps using the previously-loaded model while history records
                // the newly-selected one.
                let newModel = AppSettings.shared.selectedModel
                if newModel != lastSelectedModel {
                    lastSelectedModel = newModel
                    if !usesCloud {
                        Task { @MainActor in
                            guard self.modelManager.isDownloaded(newModel),
                                  let variant = self.modelManager.variantName(newModel),
                                  let engine = self.whisperEngine,
                                  self.coordinator.loadedWhisperModelId != newModel else { return }
                            do {
                                // Recorded only for the engine still in use (step-1 review #7).
                                guard try await self.coordinator.load(newModel, variant: variant, into: engine) else { return }
                                self.modelManager.failedToLoadModelId = nil
                                NSLog("[MetaWhisp] ✅ Reloaded on model select: \(variant)")
                            } catch {
                                NSLog("[MetaWhisp] ❌ Reload-on-select failed: \(error)")
                                // Codex — a swallowed failure left Settings
                                // rendering a calm "ACTIVE" next to a model that
                                // never loaded, with no way to retry.
                                self.coordinator.lastError = "Failed to load model: \(error.localizedDescription)"
                                self.modelManager.failedToLoadModelId = newModel
                            }
                        }
                    }
                }
                guard usesCloud != lastUsesCloud else { return }
                lastUsesCloud = usesCloud
                Task { @MainActor in
                    if usesCloud {
                        NSLog("[MetaWhisp] ☁️ Cloud in use — deallocating WhisperKit to free RAM")
                        // ITER-058.3 (Codex) — a runtime switch to cloud must
                        // also kill an in-flight background best-model download
                        // and the upgrade plan; previously only the onboarding
                        // path cleared the flag and the 950 MB kept downloading.
                        let quickStartOwned = AppSettings.shared.pendingBestModelUpgrade
                        AppSettings.shared.pendingBestModelUpgrade = false
                        if ModelBootstrap.shouldCancelDownload(
                            currentDownloadModel: self.modelManager.currentDownloadModel,
                            quickStartOwned: quickStartOwned) {
                            self.modelManager.cancelDownload()
                            NSLog("[ModelBootstrap] Cancelled in-flight local download — cloud path active")
                        }
                        await self.whisperEngine?.unloadModel()
                        self.whisperEngine = nil
                        self.coordinator.whisperEngine = nil
                        self.coordinator.loadedWhisperModelId = nil
                    } else {
                        NSLog("[MetaWhisp] 💻 On-device in use — creating WhisperKit engine...")
                        let engine = WhisperKitEngine(downloadBase: self.modelManager.folder.base)
                        self.whisperEngine = engine
                        self.coordinator.whisperEngine = engine
                        self.coordinator.loadedWhisperModelId = nil
                        let modelId = AppSettings.shared.selectedModel
                        if self.modelManager.isDownloaded(modelId),
                           let variant = self.modelManager.variantName(modelId) {
                            do {
                                guard try await self.coordinator.load(modelId, variant: variant, into: engine) else { return }
                                self.modelManager.failedToLoadModelId = nil
                                NSLog("[MetaWhisp] ✅ Model loaded successfully")
                            } catch {
                                NSLog("[MetaWhisp] ❌ Failed to load model: \(error)")
                                self.coordinator.lastError = "Failed to load model: \(error.localizedDescription)"
                                // Same reason as reload-on-select: the Settings
                                // row must turn into RETRY, not stay "ACTIVE".
                                self.modelManager.failedToLoadModelId = modelId
                            }
                        } else {
                            // A4 — standing in for a cloud that can't be used: a
                            // model on disk is picked (the selected-model observer
                            // loads it) or the quick model downloads (the load
                            // follows its download).
                            self.modelPreparer.prepareInPlaceOfCloud()
                        }
                    }
                }
            }
            .store(in: &cancellables)

        // FREE-1: a model finishing download must also be LOADED into the engine.
        // The engine-change observer above only fires on an engine SWITCH;
        // onboarding sets "ondevice" (already the default), so a freshly-
        // downloaded model would sit on disk unloaded → "Engine not ready" on the
        // first dictation. Auto-load it here and publish readiness.
        modelManager.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in
                guard let self, phase == .done else { return }
                guard !self.coordinator.usesCloud else {
                    // Cloud engine active but a download just finished — still
                    // drive the background upgrade bookkeeping (ITER-058.3).
                    self.driveModelUpgrade()
                    return
                }
                if self.modelPreparer.downloadFinished() { return }
                let modelId = AppSettings.shared.selectedModel
                guard self.modelManager.isDownloaded(modelId),
                      let variant = self.modelManager.variantName(modelId),
                      let engine = self.whisperEngine,
                      self.coordinator.loadedWhisperModelId != modelId else {
                    self.driveModelUpgrade()
                    return
                }
                Task { @MainActor in
                    do {
                        guard try await self.coordinator.load(modelId, variant: variant, into: engine) else { return }
                        self.modelManager.failedToLoadModelId = nil
                        NSLog("[MetaWhisp] ✅ Auto-loaded downloaded model: \(variant)")
                        // ITER-058.3 — background best-model upgrade driver:
                        // after Base loads, start the Large download; after
                        // Large lands, hot-swap. Success path ONLY — driving
                        // after a failure would clobber the .failed surface
                        // with .downloading (review finding).
                        self.driveModelUpgrade()
                    } catch {
                        NSLog("[MetaWhisp] ❌ Auto-load failed: \(error)")
                        // ITER-058.3 (closes ITER-051 §1 P1) — a swallowed load
                        // failure used to block onboarding NEXT forever next to
                        // a ✓-marked model. Surface it where the wizard (and
                        // Settings) already render download failures. The RETRY
                        // affordance re-runs startDownload (cached files =
                        // seconds) → .done → this load retries.
                        self.modelManager.phase = .failed(
                            "Model downloaded but failed to load — tap RETRY")
                        self.modelManager.failedToLoadModelId = modelId
                        self.coordinator.lastError = "Model failed to load: \(error.localizedDescription)"
                    }
                }
            }
            .store(in: &cancellables)
    }

    /// ITER-058.3 — one step of the quick-start → best-model upgrade plan.
    /// The decision is `ModelPreparer.upgradeAction` (keyed on the engine, C5);
    /// this just executes it.
    @MainActor func driveModelUpgrade() {
        let settings = AppSettings.shared
        let action = modelPreparer.upgradeAction()
        switch action {
        case .none:
            break
        case .cancelPlan:
            // The user went cloud — no local upgrade, no notification.
            settings.pendingBestModelUpgrade = false
            // Also stop an in-flight best-model download (review: clearing the
            // flag alone still delivered the remaining ~950 MB).
            if modelManager.currentDownloadModel == ModelBootstrap.bestModelId {
                modelManager.cancelDownload()
            }
            NSLog("[ModelBootstrap] Upgrade plan cancelled — cloud path active")
        case .startDownload:
            NSLog("[ModelBootstrap] ⬇️ Best model downloading in background")
            modelManager.startDownload(ModelBootstrap.bestModelId)
        case .swapNow:
            Task { @MainActor in await self.performBestModelSwap() }
        case .skipLowDisk:
            settings.pendingBestModelUpgrade = false
            NSLog("[ModelBootstrap] ⚠️ Best-model upgrade skipped — low disk")
            MWNotificationStack.shared.push(MWNotification(
                kind: .advice, title: "Model upgrade skipped",
                body: "Not enough free space for the best model (~2.5 GB needed). Get it anytime in Settings → Models."))
        }
    }

    /// ITER-058.3 (review-hardened) — the swap LOADS FIRST, announces after.
    /// selectedModel/pending/notification flip only on a successful load, so:
    /// - a corrupt partial download (quit mid-950 MB) never becomes "active";
    /// - onboarding readiness (loadedWhisperModelId == selectedModel) never
    ///   dips during the minutes-long first CoreML load — Base keeps serving.
    /// On load failure the partial model dir is deleted and the plan re-drives
    /// (bounded: gives up if the files can't be removed).
    private var isSwappingBestModel = false

    /// The plan can die while a swap load runs for minutes (explicit Settings
    /// pick, the cloud engine chosen) — commit nothing in that case. Pro alone
    /// doesn't end it (C5): a Pro user may keep the on-device engine.
    @MainActor private func upgradePlanStillActive() -> Bool {
        let s = AppSettings.shared
        return s.pendingBestModelUpgrade
            && s.selectedModel == ModelBootstrap.quickModelId
            && !coordinator.usesCloud
    }

    @MainActor private func performBestModelSwap() async {
        guard !isSwappingBestModel else { return }
        guard upgradePlanStillActive() else { return }
        let settings = AppSettings.shared
        guard let engine = whisperEngine,
              let variant = modelManager.variantName(ModelBootstrap.bestModelId) else { return }
        isSwappingBestModel = true
        defer { isSwappingBestModel = false }
        do {
            try await engine.loadModel(variant, progressHandler: nil)
            // A swap load runs for minutes — long enough for a cloud round-trip
            // (cloud → on-device) to REPLACE `whisperEngine` underneath it. A
            // stale task must never speak for the live engine (Codex: it could
            // set `loadedWhisperModelId` while the real engine was still
            // loading, so onboarding read "ready" on an engine that wasn't).
            guard whisperEngine === engine, coordinator.whisperEngine === engine else {
                await engine.unloadModel()
                NSLog("[ModelBootstrap] Swap landed on a stale engine — unloaded it, global state untouched")
                return
            }
            // The kit is ALREADY swapped inside loadModel — record reality
            // immediately (Codex: the old code checked the plan first, so for
            // the length of the check/restore the engine ran Large while
            // `loadedWhisperModelId` still claimed Base).
            coordinator.loadedWhisperModelId = ModelBootstrap.bestModelId
            // Re-check after the minutes-long first CoreML load: the user may
            // have explicitly picked another model or gone cloud/Pro meanwhile
            // — their choice wins; restore their engine and walk away.
            guard upgradePlanStillActive() else {
                NSLog("[ModelBootstrap] Swap finished but the plan died mid-load — restoring user's pick")
                let chosen = settings.selectedModel
                // Cloud won the race: the engine-switch observer already
                // unloaded ITS reference, but this task holds the old engine —
                // which now has Large resident. Free it and stop claiming a
                // loaded model (Codex: reopened the "cloud frees RAM / don't
                // lie about the loaded model" hole).
                if coordinator.usesCloud {
                    await engine.unloadModel()
                    if self.whisperEngine === engine { self.whisperEngine = nil }
                    coordinator.loadedWhisperModelId = nil
                    NSLog("[ModelBootstrap] Cloud won mid-swap — unloaded the local engine")
                    return
                }
                if modelManager.isDownloaded(chosen),
                   let chosenVariant = modelManager.variantName(chosen) {
                    do {
                        try await engine.loadModel(chosenVariant, progressHandler: nil)
                        guard whisperEngine === engine, coordinator.whisperEngine === engine else {
                            await engine.unloadModel()
                            return
                        }
                        coordinator.loadedWhisperModelId = chosen
                    } catch {
                        // Never lie about which model is running (Codex: `try?`
                        // swallowed this and left a silent settings/engine
                        // mismatch). State stays truthful; the error is visible.
                        NSLog("[ModelBootstrap] ⚠️ Could not restore %@ after aborted swap: %@",
                              chosen, error.localizedDescription)
                        coordinator.lastError =
                            "Couldn't switch back to \(chosen) — still using Large V3 Turbo. Pick it again in Settings."
                        // …and mark it, or Settings paints a calm ACTIVE on the
                        // model that just refused to load (Codex).
                        modelManager.failedToLoadModelId = chosen
                    }
                }
                return
            }
            // Loaded-first ordering: the FREE-7 selectedModel observer sees
            // loadedWhisperModelId already equal and no-ops (no double load).
            coordinator.loadedWhisperModelId = ModelBootstrap.bestModelId
            modelManager.failedToLoadModelId = nil
            settings.selectedModel = ModelBootstrap.bestModelId
            settings.pendingBestModelUpgrade = false
            settings.bestModelUpgradeAttempts = 0
            // A stale .failed from an earlier Base hiccup must not keep showing
            // "retry" next to a working upgraded engine.
            if case .failed = modelManager.phase { modelManager.phase = .done }
            NSLog("[ModelBootstrap] ✅ Upgraded to Large V3 Turbo")
            MWNotificationStack.shared.push(MWNotification(
                kind: .advice, title: "Model upgraded",
                body: "Large V3 Turbo is now active — best transcription quality."))
        } catch {
            // Retry cap (review): without it a deterministic load failure loops
            // download → fail → delete → re-download forever. Transient failures
            // keep the files — WhisperKit's loader self-repairs missing pieces
            // on the next attempt (next .done event or next launch).
            // The best model is on disk but doesn't load — say so, so its card
            // offers RETRY instead of a ✓ (Codex).
            modelManager.failedToLoadModelId = ModelBootstrap.bestModelId
            let attempts = settings.bestModelUpgradeAttempts + 1
            settings.bestModelUpgradeAttempts = attempts
            if attempts >= 3 {
                settings.pendingBestModelUpgrade = false
                ModelManagerService.removeBrokenModel(variant: variant, folder: modelManager.folder)
                modelManager.refreshDownloaded()
                // Drop the marker only if the files ACTUALLY went away. A failed
                // delete (dir busy, permissions) leaves the broken model on disk
                // — clearing it there would paint a healthy ✓ on it (Codex).
                if !modelManager.isDownloaded(ModelBootstrap.bestModelId) {
                    modelManager.failedToLoadModelId = nil
                }
                NSLog("[ModelBootstrap] ❌ Best-model load failed %d times (%@) — upgrade abandoned",
                      attempts, error.localizedDescription)
                MWNotificationStack.shared.push(MWNotification(
                    kind: .advice, title: "Model upgrade paused",
                    body: "The best model couldn't load on this Mac — keeping the quick model. You can try Large V3 Turbo in Settings anytime."))
            } else {
                NSLog("[ModelBootstrap] ⚠️ Best-model load failed (attempt %d/3, %@) — will retry later",
                      attempts, error.localizedDescription)
            }
        }
    }

    @objc private func togglePopover() {
        if popover.isShown {
            closePopover()
        } else if let button = statusItem.button {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()

            // Close popover when clicking outside
            eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                self?.closePopover()
            }
        }
    }

    private func closePopover() {
        popover.performClose(nil)
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
    }

    /// The onboarding — at the first launch, and from Settings' "Show onboarding".
    /// ITER-085 — the Target window. From Settings (`turningOn`) it opens on the Pro screen and takes the keyboard;
    /// after the update it takes nothing.
    func showTargetIntro(turningOn: Bool, takesFocus: Bool) {
        targetIntroWindow.show(turningOn: turningOn, takesFocus: takesFocus)
    }

    /// The Target window after the update: once, at the first idle moment from 10 s after launch, to someone who
    /// finished the onboarding before Target existed. Busy — a recording, a meeting, an errand, the onboarding window —
    /// only postpones it to the next check; the end of that busy spell releases it.
    private func scheduleTargetIntro() {
        let launched = Date()
        targetIntroCheck = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let gate = TargetIntro.gate(seen: TargetIntro.isSeen(), onboarded: AppSettings.shared.hasCompletedOnboarding,
                                            sinceLaunch: Date().timeIntervalSince(launched),
                                            busy: self.leaseTracker.current != .idle || self.onboardingWindow.window != nil)
                switch gate {
                case .wait:
                    return
                case .never:
                    break
                case .show:
                    TargetIntro.markSeen()
                    self.showTargetIntro(turningOn: false, takesFocus: false)
                }
                self.targetIntroCheck?.invalidate()
                self.targetIntroCheck = nil
            }
        }
    }

    /// ITER-085 — a Free user who pressed Turn on Target and then paid: when Pro becomes active (now, or at a launch
    /// that finds it cached), Target is turned on and a banner says so — within 7 days of the press, and once.
    private func watchForTargetAfterPayment() {
        LicenseService.shared.$isPro
            .removeDuplicates()
            .sink { isPro in
                Task { @MainActor in
                    guard let wantedAt = TargetIntro.wantedAt() else { return }
                    if TargetIntro.turnsOn(wantedAt: wantedAt, isPro: isPro, now: Date()) {
                        AppSettings.shared.processingMode = ProcessingMode.target.rawValue
                        TargetIntro.forgetWanted()
                        NSLog("[TargetIntro] Pro is active — Target turned on, as the user asked")
                        NotificationService.shared.postSignInResult(
                            title: "Target is on", body: "Pro is active. Your words now fit the place they go.")
                    } else if !TargetIntro.turnsOn(wantedAt: wantedAt, isPro: true, now: Date()) {
                        TargetIntro.forgetWanted()   // older than 7 days: never out of the blue
                    }
                }
            }
            .store(in: &cancellables)
    }

    func showOnboarding() {
        onboardingWindow.dependencies = .init(
            coordinator: coordinator, modelPreparer: modelPreparer, captureArbiter: captureArbiter, microphone: practiceMic,
            openMainWindow: { [weak self] in self?.openMainWindow(tab: .dashboard) })
        onboardingWindow.show()
    }

    func openMainWindow(tab: MainWindowView.SidebarTab? = nil) {
        closePopover()
        mainWindow.open(
            coordinator: coordinator,
            modelManager: modelManager,
            modelPreparer: modelPreparer,
            recorder: recorder,
            historyService: historyService,
            projectAggregator: projectAggregator,
            initialTab: tab
        )
    }

    private func setupServices() async {
        // 0–2. PRD P0 1 — permissions are read here and never asked for, in any
        // state: the microphone on the first record press, Accessibility from
        // its own button. A granted microphone is pre-warmed (eliminates the
        // ~150ms cold start); a missing one is said in the popover's red line.
        coordinator.prepareMicrophoneAtLaunch()
        // TASK-74 step 2 — the speech classifier loads a few seconds after launch, off the main thread, unless the first
        // recording needs it sooner.
        SpeechWarmUp.shared.startAfterLaunch()
        NSLog("[MetaWhisp] Accessibility: %@", AXIsProcessTrusted() ? "YES" : "NO — not asked at launch")

        // ITER-075 step 0, US-0.3 — a permission granted at any time takes
        // effect at once, with no restart. Wired and started here, right before
        // the hotkeys are installed, so the monitor starts from the permissions
        // as they are now and no grant between the two is missed.
        let reactions = PermissionReactions(
            rearmGlobalKeys: { [weak self] in
                guard let self else { return }
                self.hotkeyService.reinstallMonitors()
                self.screenAgentInboxHotkey?.unregister()
                if AppSettings.shared.globalInputEnabled { self.screenAgentInboxHotkey?.register() }
            },
            rearmLayoutFix: { [weak self] in self?.layoutSwitchController.start().rawValue ?? "gone" },
            refreshSettings: { PermissionsService.shared.refresh() },
            screenContextShouldStart: { [weak self] in
                guard let self else { return false }
                return self.screenContextWired && AppSettings.shared.screenContextOn && !self.screenContext.isActive
            },
            startScreenContext: { [weak self] in
                self?.screenContext.startMonitoring(interval: AppSettings.shared.screenContextInterval)
            }
        )
        permissionMonitor.onAccessibility = { reactions.accessibility($0) }
        permissionMonitor.onScreenRecording = { reactions.screenRecording($0) }
        permissionMonitor.start()

        // 3. Hotkeys: Right ⌘ = transcribe, Right ⌥ tap = voice+translate, Right ⌥ hold = translate selection
        if AppSettings.shared.globalInputEnabled {
            hotkeyService.register(
                onToggle: hotkey({ $0.toggle() }, practice: { $0.toggle() }),
                onPTTStart: hotkey({ $0.startPTT() }, practice: { $0.startPTT() }),
                onPTTStop: hotkey({ $0.stopPTT() }, practice: { $0.stopPTT() }),
                onTranslateToggle: hotkey({ $0.toggleWithTranslation() }, practice: { $0.toggle() }),
                onTranslateLongPress: { [weak self] in self?.selectionTranslator.translateSelection() },
                onVoiceQuestionStart: hotkey({ $0.startVoiceQuestion() }, practice: { $0.startVoiceQuestion() }),
                onVoiceQuestionStop: hotkey({ $0.stopVoiceQuestion() }, practice: { $0.stopVoiceQuestion() })
            )
            // ITER-076 P5 — the meeting-help shortcut is a Carbon hot key: the
            // app sees it as a hot key press and never as a key event. It has
            // to reach the hot key service, or a Right ⌥ inside the combo
            // reads as a translate tap.
            MeetingHelpHotkey.shared.hotkeyService = hotkeyService
        } else {
            NSLog("[HotkeyService] global input is off in this copy (the Dev app's default) — no hotkeys")
        }

        layoutSwitchController.onAutomaticCorrection = { [weak self] correction in
            self?.layoutFixFeedback.show(correction)
        }
        let layoutFixState = layoutSwitchController.start()
        NSLog("[LayoutFix] Runtime state: %@", layoutFixState.rawValue)
        NSLog("[LayoutFix] Armed: auto=%@, doubleShift=%@, switchSource=%@, inputSource=%@", AppSettings.shared.layoutFixAutoEnabled ? "on" : "off", AppSettings.shared.layoutFixDoubleShiftEnabled ? "on" : "off", AppSettings.shared.layoutFixSwitchInputSource ? "on" : "off", InputSourceService().currentLayout()?.rawValue ?? "unsupported")

        // 4. Find downloaded models
        await modelManager.fetchAvailableModels()
        NSLog("[MetaWhisp] Downloaded models: %@", "\(modelManager.downloadedModels)")
        // The red line follows the engine's state from here on (step-1 review
        // #11) — fed once the models on disk are known, so it never reads an
        // unlisted model as a missing one.
        modelPreparer.feedStatusLine()
        // TASK-26 — a speech model is fetched before the plan's cloud minutes run out; the counts are asked for now and
        // with every re-check of the license.
        LicenseService.shared.$usage
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            // The counts as they are by then: another account's are gone.
            .sink { [weak self] _ in if let usage = LicenseService.shared.usage { self?.modelPreparer.prepareAheadOfLimit(usage) } }
            .store(in: &cancellables)
        Task { await LicenseService.shared.fetchUsage() }

        // 5. A1 — the launch keeps the engine the user chose: cloud is set only by
        // this Mac's first Pro activation (`ProCloudDefault`), never here.

        // 5a. ITER-034.3 (2026-05-11) — one-time auto-promote `processingMode`
        // from default "raw" to "structured" for Pro users. User feedback:
        // «никогда не структурирует текст и не добавляет буллеты хотя должен».
        // Pro pays for the AI cleanup-with-bullets feature, so they should get
        // it without having to find Settings → Processing Mode. Flag-gated so
        // we only do this ONCE — if the user explicitly moves back to "raw"
        // later, we don't fight them on the next launch.
        if LicenseService.shared.isPro
            && !AppSettings.shared.didAutoPromoteProcessingMode
            && AppSettings.shared.processingMode == "raw" {
            NSLog("[MetaWhisp] 🔄 Pro on default raw — auto-promoting processingMode to structured")
            AppSettings.shared.processingMode = "structured"
        }
        // Mark as done regardless of whether we promoted (Free users, or Pro
        // users who'd already moved off raw — neither needs the promotion
        // again on the next launch).
        AppSettings.shared.didAutoPromoteProcessingMode = true

        // 6. Load selected model (skip while cloud is the engine in use — WhisperKit not created, saves ~1 GB RAM)
        let isCloudMode = coordinator.usesCloud
        var launchLoadRuns = false
        if isCloudMode {
            NSLog("[MetaWhisp] ☁️ Cloud transcription in use — WhisperKit not loaded (RAM saved)")
        } else {
            let engine = WhisperKitEngine(downloadBase: modelManager.folder.base)
            self.whisperEngine = engine
            self.coordinator.whisperEngine = engine

            let modelId = AppSettings.shared.selectedModel
            NSLog("[MetaWhisp] Selected model: %@, language: %@", modelId, AppSettings.shared.transcriptionLanguage)

            if modelManager.isDownloaded(modelId),
               let variant = modelManager.variantName(modelId)
            {
                // The weights load in full now (WhisperKitEngine `load: true`,
                // step-1 review #8) — long the first time on a Mac — so launch
                // goes on without waiting, and the upgrade step (6a) follows
                // this load: a swap into the same engine must not race it.
                launchLoadRuns = true
                NSLog("[MetaWhisp] Loading model in the background: \(variant)...")
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    do {
                        if try await coordinator.load(modelId, variant: variant, into: engine) {
                            modelManager.failedToLoadModelId = nil
                            NSLog("[MetaWhisp] ✅ Model loaded successfully")
                        }
                    } catch {
                        NSLog("[MetaWhisp] ❌ Failed to load model: \(error)")
                        coordinator.lastError = "Failed to load model: \(error.localizedDescription)"
                        // ITER-058.3 (Codex) — surface it so the wizard/Settings
                        // offer a reachable RETRY instead of a ✓-looking dead model.
                        modelManager.phase = .failed("Model failed to load — tap RETRY")
                        modelManager.failedToLoadModelId = modelId
                    }
                    driveModelUpgrade()
                }
            } else {
                NSLog("[MetaWhisp] ⚠️ No downloaded model found for '\(modelId)'")
                // A4 — cloud chosen but out of reach: the on-device engine gets a model now.
                modelPreparer.prepareInPlaceOfCloud()
            }
        }
        coordinator.refreshStatusLine()

        // 6a. ITER-058.3 — resume an interrupted quick-start upgrade. Runs
        // strictly AFTER engine creation (step 6: a resumed swap needs a live
        // engine to load into; the cloud engine cancels the plan instead of
        // downloading ~1 GB) — after the launch
        // load itself when one runs (its task drives it). Base-first rule
        // lives in upgradeAction — a quit mid-Base-download resumes Base via
        // the wizard, not by grabbing the slot for the 950 MB model.
        if !launchLoadRuns { driveModelUpgrade() }

        // 7. Configure screen context with persistence
        screenContext.configure(modelContainer: historyService.modelContainer)
        // Call auto-detection hook (ITER-002): piggy-back on the existing window-polling loop.
        screenContext.onCallContext = { [weak self] callName in
            self?.handleCallContext(callName)
        }

        // ITER-026 v2 — fast 1-sec polling loop drives `MeetingAutoStartGate`.
        // Gate requires `frontmost + fullscreen` sustained 10s before
        // proposing auto-start; replaces the old "first detect → 5s countdown
        // → start" path which fired on any single tick that matched.
        startMeetingAutoStartTickLoop()

        // ITER-012: layered defense against zombie meeting recordings. MeetingRecorder
        // can self-stop on silence or max-duration; route both back through the same
        // pipeline as a manual stop so transcription/extraction still runs.
        meetingRecorder.onAutoStop = { [weak self] reason in
            guard let self else { return }
            NSLog("[MeetingRecorder] Auto-stop fired: %@", String(describing: reason))
            NotificationService.shared.postMeetingAutoStopped(reason: reason)
            self.stopMeetingRecording(reason: "recorder-auto-stop:\(reason)")
        }
        // ITER-083 release review — a start that never recorded leaves no
        // recording behind. Its snapshot held the call's last meeting open as
        // a continuation until the app restarted, and its calendar-end check
        // waited on nothing. It counts as a start that captured nothing, so a
        // call with no audio is tried at most three times while in front.
        meetingRecorder.onStartAbandoned = { [weak self] in
            guard let self else { return }
            if self.didAutoStartRecording { MeetingAutoStartGate.shared.startCapturedNothing() }
            self.didAutoStartRecording = false
            self.currentRecording = nil
            self.calendarHardStopTask?.cancel()
            self.calendarHardStopTask = nil
        }
        // ITER-083 — the silence stop asks the one end rule: a call the
        // detector still sees holds the recording, up to 15 quiet minutes.
        // TASK-46 — a call still on is not ended by quiet; one that let go is,
        // its page in front or not.
        meetingRecorder.endsOnQuiet = { [weak self] quietFor, window in
            MeetingEndPolicy.quietEnds(quietFor: quietFor, quietNeeded: window,
                                       lastCallSeenAt: self?.screenContext.lastCallSeenAt, now: Date(),
                                       call: self.map { $0.callWatch.callState(
                                           generation: $0.meetingRecorder.recordingGeneration) } ?? .unknown)
        }
        // ITER-026 v2 — manual recordings get a non-blocking 2h reminder
        // instead of auto-stop. Card just informs; recording continues until
        // the user presses STOP.
        meetingRecorder.onManualHeartbeat = { [weak self] in
            guard let self, self.meetingRecorder.isRecording else { return }
            let note = MWNotification(
                kind: .recordingStopped,
                title: "Recording: 2 hours elapsed",
                body: "Manual recording is still going. Tap × if you want to keep it running.",
                onTap: nil  // tap doesn't stop — manual mode requires explicit STOP
            )
            MWNotificationStack.shared.push(note)
            // Re-arm so the card fires again every 2h until user stops.
            // Implemented by armManualHeartbeat reset on next start; for now
            // this is one-shot. Most manual recordings end well before the
            // second 2h mark anyway.
            _ = self  // keep weak-self happy for the closure
        }
        // Realtime task reactor (ITER-006): fire LLM task classifier on each new ScreenContext.
        // Self-gated by settings toggle + debounce — wiring is fire-and-forget.
        screenAgentDelivery = ScreenAgentDeliveryService(container: historyService.modelContainer)
        screenAgentVision = ScreenAgentVisionClient(
            transport: ScreenAgentProVisionTransport(
                licenseKey: { LicenseService.shared.aiKey }),
            cache: screenContext.frameCache)
        realtimeScreenReactor.configure(modelContainer: historyService.modelContainer)
        realtimeScreenReactor.meetingRecorder = meetingRecorder
        screenContext.onContextPersisted = { [weak self] ctx, forcedReread in
            // ITER-064A.4 — two independent consumers of the same context. The
            // reactor's model call is allowed 20 s; the proactive path used to
            // wait behind it and so evaluated screens the user had left.
            // ITER-015 — proactive is gated hard by settings / cooldown /
            // blacklist inside `onNewContext`.
            ScreenContextFanout.dispatch(
                ctx,
                isForcedReread: forcedReread,
                // U1 — the hints and the task reactor run only with the Ultra switch on.
                ultra: UltraFeatures.isOn(),
                toTaskReactor: { [weak self] c in await self?.realtimeScreenReactor.react(to: c) },
                toProactive: { [weak self] c in self?.proactiveContextService.onNewContext(c) }
            )
        }
        if AppSettings.shared.screenContextOn {
            // Degraded gating lives inside ScreenContextService.startMonitoring so it
            // covers every start path (launch / Settings toggle / didBecomeActive).
            let interval = AppSettings.shared.screenContextInterval
            screenContext.startMonitoring(interval: interval)
        }
        screenContextWired = true

        // 9a. Configure MemoryExtractor + TaskExtractor — both trigger-based on voice transcription.
        // : voice transcript input, not periodic screen OCR polling.
        // spec://iterations/ITER-001#architecture.extractor + spec://BACKLOG#B1
        memoryExtractor.configure(modelContainer: historyService.modelContainer)
        taskExtractor.configure(modelContainer: historyService.modelContainer)
        // SB-1 — drain any conversations left queued by a previous session
        // (app quit/crash before extraction completed), now that the container
        // is configured.
        memoryExtractor.backfillPending()
        taskExtractor.backfillPending()

        // 9c. Configure ChatService (RAG over memories + transcripts + tasks + screen OCR).
        // spec://BACKLOG#B2 + spec://iterations/ITER-003-screen-aware-intelligence#scope.1
        chatService.configure(modelContainer: historyService.modelContainer)
        // An errand's result comes back to MetaChat when it ends (ITER-076 B2).
        chatService.observeErrands(AgentService.shared.events)
        // ITER-076 stage 9d (№ 21) — the errands a crash cut off end now, in MetaChat; before the cards listen: a
        // relaunched app shows no card.
        AgentService.shared.endInterrupted()
        // Each errand shows its card top-right, in the notification column
        // (ITER-076 I-11); its buttons go to the service, the Sheet to the
        // browser, the result to MetaChat.
        ErrandCardStack.shared.observe(AgentService.shared.events, service: AgentService.shared,
                                       openSheet: { NSWorkspace.shared.open($0) },
                                       openResult: { [weak self] in self?.openErrandResult($0) })
        // The disclosure before the first errand (ITER-076 stage 8b): shown while an errand waits for the user's
        // Allow; its answer goes to the service.
        agentDisclosure = AgentDisclosureController(disclosure: AgentService.shared.$disclosure.eraseToAnyPublisher(),
                                                    allow: { AgentService.shared.allow() },
                                                    notNow: { AgentService.shared.notNow() })
        chatService.screenContext = screenContext
        // ITER-014 — let MetaChat see active project clusters via <active_projects>.
        chatService.projectAggregator = projectAggregator
        // ITER-016 — wire tool executor for conversational mutation.
        // ITER-017 v3 — also pass embeddingService so search* read-only tools rank semantically.
        chatToolExecutor.configure(
            modelContainer: historyService.modelContainer,
            embeddingService: embeddingService
        )
        chatService.toolExecutor = chatToolExecutor
        // ITER-076 stage 11 — `doHere` works in the window the user looks at: the last app they activated that is
        // not MetaWhisp, followed from launch on.
        UserWindow.shared.start()

        // 9d. Configure ConversationGrouper (C1.1) + StructuredGenerator (C1.2).
        // Grouper fires StructuredGenerator + extractors on conversation close.
        conversationGrouper.configure(modelContainer: historyService.modelContainer)

        // FEAT-0006 — agents read memories, conversations and tasks live through the tracker socket; the old
        // read-only snapshot file (`mcp-snapshot.json`) is no longer written, and a copy an older version left on
        // disk is deleted.
        TrackerStore.removeLegacySnapshot()
        // AUD-007 / ITER-049 A2b — in a degraded (temporary in-memory) session the
        // store is empty; background extractors/exporters would process nothing.
        // Keep degraded a read-only recovery shell: services are still
        // configured (so the UI doesn't crash) but their periodic timers / one-shot
        // writers never start. In a healthy session storeHealthy == true, so the
        // normal path is unchanged.
        let storeHealthy = historyService.health.isHealthy
        structuredGenerator.configure(modelContainer: historyService.modelContainer)
        // Wire embedding so StructuredGenerator embeds each closed conversation
        // right after title/overview populate (ITER-011).
        structuredGenerator.embeddingService = embeddingService
        // Wire project aggregator so StructuredGenerator seeds ProjectAlias rows
        // on close (ITER-014).
        structuredGenerator.projectAggregator = projectAggregator
        // Wire calendar reader so StructuredGenerator links closed conversations
        // to matching EKEvents (ITER-018). Linker is no-op when calendar is OFF.
        structuredGenerator.calendarReader = calendarReader

        // One-time backfill on launch + periodic 30-min sweep (ITER-021).
        // Launch covers conversations that closed before the app was running;
        // periodic catches anything that closes WHILE the app is up but the
        // proxy was briefly unavailable. Together they make "Quick note" stuck
        // forever impossible.
        if storeHealthy {
            Task { @MainActor [weak self] in
                await self?.structuredGenerator.backfillPlaceholders()
                self?.structuredGenerator.startPeriodicBackfill()
                // ITER-075 step 1 (1.5) — summaries left queued by an earlier
                // session run now, and once, the untitled conversations join them.
                self?.structuredGenerator.enqueueUntitledOnce()
                await self?.structuredGenerator.drainQueue()
            }
        }

        // 9d+. Embedding service (ITER-008 + ITER-011) — semantic RAG + dedup for Pro users.
        embeddingService.configure(modelContainer: historyService.modelContainer)
        // (ITER-057.1 promotion loop starts further down, strictly AFTER the
        // ITER-007 staged-tasks migration — see that Task block.)

        // ITER-026 — one-time cleanup of calendar-derived TaskItems. The old
        // CalendarReaderService.scanNow pipeline turned every upcoming event
        // into a "task" (~10/day at this user's density), polluting chat
        // context for weeks. The pipeline is gone; here we dismiss whatever
        // it left behind so the user doesn't have to bulk-clean by hand.
        Task { @MainActor [weak self] in
            // ITER-049 A2 — these one-time store migrations set persistent @AppStorage
            // flags; running them against the empty degraded store would mark them done
            // and skip the real migration forever. cleanupStaleRecoveryWavs is store-free.
            if storeHealthy {
                self?.migrateCalendarTasksOnce()
                self?.migrateSilenceStopMinutesOnce()
            }
            // ITER-034.2 (2026-05-11) — prune Recovery/ orphans (>7 days old).
            // Daily audit found 12 MB of stale .wav files from May 7-8, no
            // cleanup code anywhere in the project. Idempotent: zero-op when
            // dir is fresh, deletes whatever's >7d when there's accumulated
            // junk. Not gated by a flag because deleting old wavs is always
            // safe — recovery only re-uses files written this session.
            self?.cleanupStaleRecoveryWavs()
            // ITER-053.1 — screen-history retention. Raw OCR rows and Rewind
            // observations past their windows are deleted at launch (and every
            // 12h below). Gated on storeHealthy like the migrations: pruning
            // against a degraded in-memory store would be a silent no-op that
            // never touches the real data.
            if storeHealthy {
                self?.pruneScreenHistory()
                // ITER-053.4 slice 2 — semantic backfill runs AFTER the prune
                // (never embed rows that retention is about to delete) and only
                // while the user has screen capture enabled (Codex review —
                // a disabled toggle must also stop cloud embedding of old rows).
                if AppSettings.shared.screenContextOn, let self {
                    self.embeddingService.backfillObservationEmbeddings(in: self.historyService.modelContainer)
                }
            }
        }

        // ITER-053.1 — repeat the retention prune every 12h for long-running
        // sessions (the app lives in the menu bar for weeks; launch-only
        // pruning would let the store creep between restarts).
        screenRetentionTimer = Timer.scheduledTimer(withTimeInterval: 12 * 3600, repeats: true) { _ in
            Task { @MainActor [weak self] in self?.pruneScreenHistory() }
        }

        // ITER-027 — Proactive context service is now powered by the
        // InsightAssistantService (LLM-based insight extraction) instead
        // of cosine retrieval. embeddingService is no longer a dependency
        // here — it's still used elsewhere (MetaChat RAG, project clustering).
        proactiveContextService.configure(
            modelContainer: historyService.modelContainer,
            insightAssistant: insightAssistantService
        )

        // ITER-014 — Project aggregator. Backfills primaryProject for legacy completed
        // conversations + runs an embedding-similarity merge pass after backfill so
        // "ChatApp"/"ЧатЭп"/"ChatAppAI" collapse to one canonical row.
        // FEAT-0006 — the task tracker agents use: its own store (`Tracker.store`), the service every caller goes
        // through, and the socket the command-line tool talks to. Started before the project passes so they know
        // which projects are real.
        let trackerContainer = startTracker()
        // The passes fail closed without it: they could not tell which projects are real (review P2-5).
        projectAggregator.configure(modelContainer: historyService.modelContainer, trackerContainer: trackerContainer,
                                    trackerRequired: true)
        Task { @MainActor [weak self] in
            // ITER-049 A2 — skip project backfill + the one-shot curative pass (which
            // sets a persistent @AppStorage flag) in a degraded session.
            guard storeHealthy else { return }
            // Wait longer than the embeddings backfill so the centroid pass below has
            // vectors to work with.
            try? await Task.sleep(for: .seconds(15))
            guard let self else { return }
            await self.projectAggregator.backfillProjects(structuredGenerator: self.structuredGenerator)
            await self.projectAggregator.mergeAliases()
            // ITER-032.2 (2026-05-08) — one-shot curative pass that
            // reclassifies conversations tagged with hallucinated/typo
            // project names, then re-picks canonical-by-conversation-count,
            // then prunes orphan aliases. Runs once per major version bump
            // (gated by `@AppStorage` flag); future launches no-op.
            if !AppSettings.shared.didCurativePass_iter032_2 {
                NSLog("[ProjectAggregator] curative pass — first run after upgrade")
                _ = await self.projectAggregator.curativePass(generator: self.structuredGenerator)
                AppSettings.shared.didCurativePass_iter032_2 = true
            }
        }
        Task { @MainActor [weak self] in
            // Small delay so initial app launch isn't slowed by the backfill LLM calls.
            try? await Task.sleep(for: .seconds(3))
            await self?.embeddingService.backfillMissing()
        }

        // 9d++. Daily summary (ITER-009) — nightly recap with scheduled delivery.
        dailySummaryService.configure(modelContainer: historyService.modelContainer)
        if AppSettings.shared.dailySummaryEnabled, storeHealthy {
            dailySummaryService.startScheduler()
        }

        // ITER-022 G5 — Weekly cross-conversation pattern digest. Sunday wall-clock
        // scheduler ticks every 5 min; fires once per week.
        weeklyPatternDetector.configure(modelContainer: historyService.modelContainer)
        if AppSettings.shared.weeklyPatternsEnabled, storeHealthy {
            weeklyPatternDetector.startScheduler()
        }

        // One-time migration for Staged Tasks (ITER-007). ITER-057.1 (Codex):
        // it had NO flag and re-ran EVERY launch — demoting screen tasks the
        // user (or the promotion loop) had promoted. Flag-gated now; the
        // promotion loop starts strictly AFTER it so a launch can't promote →
        // demote → re-promote the same rows.
        Task { @MainActor in
            defer {
                // ITER-057.1 — promotion loop: keeps ≈5 screen-sourced tasks
                // active (silent startup pass; slot-vacated + 5-min safety
                // passes may notify, opt-in). Starts after the migrations above
                // settle, only against a healthy store.
                if storeHealthy {
                    TaskPromotionService.shared.configure(modelContainer: historyService.modelContainer)
                    TaskPromotionService.shared.start()
                    // ITER-057.2 — hourly LLM re-ranking of staged candidates;
                    // promotion picks by relevanceScore instead of recency.
                    TaskPrioritizationService.shared.configure(modelContainer: historyService.modelContainer)
                    TaskPrioritizationService.shared.start()
                }
            }
            // ITER-057.5 — one-time cleanup: system permission dialogs
            // (SecurityAgent / UserNotificationCenter / loginwindow) produced junk
            // tasks before the task whitelist existed («Allow keychain access for
            // xctest»). Dismiss them — the whitelist stops new ones at the source.
            if storeHealthy, !AppSettings.shared.didDismissSystemDialogTasks {
                let ctx = ModelContext(historyService.modelContainer)
                let apps = TaskExtractionFilters.systemDialogSourceApps
                let desc = FetchDescriptor<TaskItem>(
                    predicate: #Predicate<TaskItem> { !$0.isDismissed && !$0.completed })
                let junk = ((try? ctx.fetch(desc)) ?? []).filter {
                    $0.screenContextId != nil && $0.sourceApp.map(apps.contains) == true
                }
                var cleanupFailed = false
                for task in junk {
                    do {
                        // MutationService so the vault file of a promoted junk task
                        // is removed too (dismiss hook), not just the DB row.
                        // updatedAt deliberately untouched: the negative-example
                        // prompt lists sort by updatedAt, and a batch of junk
                        // dismissals must not evict the user's real dismissals.
                        try MutationService.shared.commit(.taskDismissed(task.id), in: ctx) {
                            task.isDismissed = true
                            task.status = "dismissed"
                        }
                    } catch {
                        cleanupFailed = true
                        NSLog("[AppDelegate] ⚠️ system-dialog task cleanup failed — will retry next launch: %@",
                              error.localizedDescription)
                        break
                    }
                }
                if !cleanupFailed {
                    if !junk.isEmpty {
                        NSLog("[AppDelegate] Dismissed %d junk tasks from system dialogs (ITER-057.5)", junk.count)
                    }
                    AppSettings.shared.didDismissSystemDialogTasks = true
                }
            }
            guard storeHealthy, !AppSettings.shared.didMigrateScreenTasksToStaged else { return }
            let ctx = ModelContext(historyService.modelContainer)
            let desc = FetchDescriptor<TaskItem>(
                predicate: #Predicate<TaskItem> { !$0.isDismissed }
            )
            guard let all = try? ctx.fetch(desc) else { return }
            let candidates = all.filter {
                $0.screenContextId != nil && ($0.status == nil || $0.status == "committed")
            }
            for task in candidates {
                task.status = "staged"
                task.updatedAt = Date()
            }
            if candidates.isEmpty {
                AppSettings.shared.didMigrateScreenTasksToStaged = true
            } else {
                do {
                    try ctx.save()
                    NSLog("[AppDelegate] Migrated %d existing screen-origin tasks → staged", candidates.count)
                    // Codex review — flag ONLY after a successful save; a
                    // transient failure must retry on the next launch.
                    AppSettings.shared.didMigrateScreenTasksToStaged = true
                } catch {
                    NSLog("[AppDelegate] ⚠️ staged-tasks migration save failed — will retry next launch: %@",
                          error.localizedDescription)
                }
            }
        }

        // Periodic sweep: close dictation conversations idle past the gap (10 min) so
        // extractors fire even if the user doesn't dictate again. Cheap — single
        // SwiftData fetch every 60s.
        Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(for: .seconds(60))
                self?.conversationGrouper.closeStaleConversations()
                // ITER-083 — meetings the app ended by itself, once their join
                // window has passed; and any an earlier version left in progress.
                if let self { self.conversationGrouper.settleMeetings(inFlight: self.meetingRecordingsInFlight) }
            }
        }

        // 9e. Configure ScreenExtractor (Phase 2 R1) — hourly batch analysis of screen activity.
        screenExtractor.configure(modelContainer: historyService.modelContainer)
        if AppSettings.shared.screenExtractionEnabled, storeHealthy {
            screenExtractor.startPeriodic(interval: AppSettings.shared.screenExtractionInterval)
        }

        // 9f. Configure FileIndexer + FileMemoryExtractor (Phase 3 E1).
        fileIndexer.configure(modelContainer: historyService.modelContainer)
        fileMemoryExtractor.configure(modelContainer: historyService.modelContainer)
        if AppSettings.shared.fileIndexingEnabled, storeHealthy {
            fileIndexer.startPeriodic(interval: AppSettings.shared.fileIndexingInterval)
        }

        // 9g. Configure AppleNotesReader (Phase 3 E2).
        appleNotesReader.configure(modelContainer: historyService.modelContainer)
        if AppSettings.shared.appleNotesEnabled, storeHealthy {
            appleNotesReader.startPeriodic(interval: AppSettings.shared.appleNotesInterval)
        }

        // 9g.1 Configure Obsidian export (ITER-035 v2, 2026-05-12).
        // New date-first layout via `obsidianExporter`. Legacy
        // `obsidianSync.startPeriodic()` is intentionally NOT called — its
        // append-only Journal.md path is superseded. The instance stays around
        // only so existing wiring compiles; future iteration removes it
        // entirely after migration script ships.
        obsidianExporter.configure(modelContainer: historyService.modelContainer)
        obsidianSync.configure(modelContainer: historyService.modelContainer)
        // NB: NOT calling obsidianSync.startPeriodic() — replaced by per-save hooks.

        // 9h. Configure CalendarReader (Phase 3 E3).
        calendarReader.configure(modelContainer: historyService.modelContainer)
        if AppSettings.shared.calendarReaderEnabled, storeHealthy {
            calendarReader.startPeriodic(interval: AppSettings.shared.calendarReaderInterval)
            // ITER-018 — backfill calendar links for completed conversations
            // that landed before the linker existed. Bounded to last 90 days.
            // Delayed so embeddings + projects backfills run first; this is the
            // lowest-priority pass.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(25))
                await self?.calendarReader.backfillCalendarLinks()
            }
        }

        // 9b. Configure AdviceService (kept for legacy AdviceItem display in UI only).
        // Periodic advice generation disabled — replaced by TaskExtractor.
        // spec://BACKLOG#B1
        adviceService.configure(screenContext: screenContext, modelContainer: historyService.modelContainer)
        // ITER-022 G3 — wire embedding service so memories are semantically ranked
        // against the current screen context before being fed to the advice prompt.
        adviceService.embeddingService = embeddingService

        // ITER-076 — the live hints during a meeting recording. Auto-arms via
        // Combine subscription on `meetingRecorder.$isRecording`; auto-disarms
        // on stop. No-op when settings.liveMeetingAdviceEnabled == false.
        liveMeetingAdvisor.configure(
            meetingRecorder: meetingRecorder,
            coordinator: coordinator,
            adviceService: adviceService,
            captureScreen: { [weak self] in await self?.screenContext.captureNow(isCancelled: { Task.isCancelled })?.ocrText }
        )
        // MeetingCoach needs the model container to look up UserMemory entries
        // when entities mentioned in the live transcript match prior memories.
        // Lets the LLM produce L5 cross-context suggestions instead of just L2.
        MeetingCoachService.shared.configure(modelContainer: historyService.modelContainer)

        // ITER-026 — notifications now render in-app via `MWNotificationStack`
        // (Liquid Glass cards, top-right). No OS permission needed; the
        // previous UN-based authorization probe is gone.

        // 10. Watch for intelligence settings changes
        observeIntelligenceSettings()
    }

    /// C6 — a dictation hotkey; while the onboarding practice has the
    /// microphone, the practice's instead.
    private func hotkey(_ dictation: @escaping (TranscriptionCoordinator) -> Void,
                        practice: @escaping (PracticeRecorder) -> Void) -> () -> Void {
        { [weak self] in
            guard let self else { return }
            captureArbiter.route(dictation: { dictation(self.coordinator) }, practice: practice)
        }
    }

    /// Open System Settings > Microphone page.
    func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Watch for intelligence feature toggles and react in realtime.
    private func observeIntelligenceSettings() {
        var lastVisualConsent = AppSettings.shared.screenAgentVisualConsent
        var screenSwitch = ScreenSwitch(inForce: AppSettings.shared.screenContextOn, choice: AppSettings.shared.screenContextEnabled)
        var lastAdvice = AppSettings.shared.adviceEnabled
        var meetingSwitch = ScreenSwitch(inForce: AppSettings.shared.meetingsOn, choice: AppSettings.shared.meetingRecordingEnabled)
        var lastMemories = AppSettings.shared.memoriesEnabled
        var lastAgentOn = AgentService.shared.isOn
        var lastAgentBrowser = AppSettings.shared.agentBrowser

        // TASK-26 — the plan and the user's own keys decide what is in force too; they publish before they change, so
        // they are read after.
        let planOrKey = Publishers.Merge4(LicenseService.shared.$plan.map { _ in () },
                                          LicenseService.shared.$hasCloudDictation.map { _ in () },
                                          LicenseService.shared.$isPro.map { _ in () },
                                          AppSettings.shared.objectWillChange.map { _ in () })
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).map { _ in () }
            .merge(with: planOrKey)
            // The defaults are written on any thread; the plan is the main actor's.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let newAdvice = AppSettings.shared.adviceEnabled

                // ITER-069 — revoking visual consent empties the frame cache
                // immediately; a frame captured under consent does not outlive
                // the consent it was captured under.
                let newVisualConsent = AppSettings.shared.screenAgentVisualConsent
                if newVisualConsent != lastVisualConsent {
                    lastVisualConsent = newVisualConsent
                    if !newVisualConsent {
                        Task { @MainActor in self.screenContext.frameCache.invalidateAll() }
                    }
                }

                switch screenSwitch.step(inForce: AppSettings.shared.screenContextOn, choice: AppSettings.shared.screenContextEnabled) {
                case .start(let ask):
                    Task { @MainActor in
                        // The user switched it on: this start may ask (step-1 review #1); a plan or a key never does.
                        self.screenContext.startMonitoring(interval: AppSettings.shared.screenContextInterval,
                                                           ask: ask ? PermissionAsk() : nil)
                        NSLog("[MetaWhisp] Screen context enabled")
                    }
                case .stop:
                    Task { @MainActor in
                        self.screenContext.stopMonitoring()
                        NSLog("[MetaWhisp] Screen context disabled")
                    }
                case nil:
                    break
                }

                if newAdvice != lastAdvice {
                    lastAdvice = newAdvice
                    // Periodic advice generation retired — TaskExtractor replaces it.
                    // Toggle now only affects visibility of legacy AdviceItem records in UI.
                    NSLog("[MetaWhisp] AI advice toggle: %@ (periodic disabled — see spec://BACKLOG#B1)", newAdvice ? "ON" : "OFF")
                }

                // The user's own switch: a plan or a key that brings meetings back asks nothing.
                let meetingStep = meetingSwitch.step(inForce: AppSettings.shared.meetingsOn, choice: AppSettings.shared.meetingRecordingEnabled)
                // TASK-26 — a plan or a key that closes meetings stops the one being recorded.
                if MeetingsClosedStop.stops(meetingStep, choice: AppSettings.shared.meetingRecordingEnabled,
                                            recording: self.meetingRecorder.isRecording) {
                    Task { @MainActor in self.stopForClosedMeetings() }
                }
                if meetingStep == .start(ask: true) {
                        Task { @MainActor in
                            // Warm up the permission dialog so user isn't surprised when they click Record
                            // — the user switched meetings on (step-1 review #1).
                            _ = await PermissionsService.shared.requestScreenRecording(PermissionAsk())
                            NSLog("[MetaWhisp] Meeting recording enabled (permission pre-requested)")
                        }
                }

                // Memory extraction toggle is now stateless — MemoryExtractor.triggerOnTranscription
                // checks `settings.memoriesEnabled` at fire time. Nothing to start/stop.
                let newMemories = AppSettings.shared.memoriesEnabled
                if newMemories != lastMemories {
                    lastMemories = newMemories
                    NSLog("[MetaWhisp] Memory extraction %@", newMemories ? "enabled" : "disabled")
                }

                // ITER-076 stage 8b — Settings → Agent: turned off, or the plan ended (TASK-34), every errand stops at
                // once (8.4); the other browser serves the next errand (8.3). The errand service decides what each means.
                let newAgentOn = AgentService.shared.isOn
                if newAgentOn != lastAgentOn {
                    lastAgentOn = newAgentOn
                    if !newAgentOn { Task { @MainActor in AgentService.shared.turnedOff() } }
                }
                let newAgentBrowser = AppSettings.shared.agentBrowser
                if newAgentBrowser != lastAgentBrowser {
                    lastAgentBrowser = newAgentBrowser
                    Task { @MainActor in AgentService.shared.wayChanged() }
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Call auto-detection (ITER-002)

    /// Called by `ScreenContextService.onCallContext` on **state transitions** only:
    /// - `name != nil` → call started (fired once when ANY visible window matches a call pattern)
    /// - `name == nil` → no call window anywhere — does NOT stop recording
    ///
    /// **ITER-026 (2026-05-02):** ScreenContextService now scans ALL on-screen windows
    /// (not just the frontmost) to compute `currentCall`. When the user tabs away from
    /// the meeting tab to Slack/Notion/docs the call signal stays alive because the
    /// meeting tab is still on-screen behind. Auto-stop on `name == nil` was removed
    /// entirely — `MeetingRecorder.armSilenceGuard` (10 min < threshold RMS) is the
    /// canonical audio-truth signal for "meeting really ended". Window-loss only
    /// resets `CallSessionMachine` after a 60s grace period so a brief window-list
    /// flicker doesn't fragment the session.
    ///
    /// Respects the 2 settings toggles:
    /// - `autoDetectCalls` — post notification on start
    /// - `callsAutoStartEnabled` — also auto-start recording after 5 s
    private func handleCallContext(_ callName: String?) {
        // Master gate: feature off → ignore.
        guard AppSettings.shared.meetingsOn,
              AppSettings.shared.autoDetectCalls
        else { return }

        if let callName {
            // Cancel any pending end-of-session debounce — call context returned
            // before the 180s window expired, so this was just a brief app-switch.
            if callEndedDebounceTask != nil {
                NSLog("[CallDetect] callContext returned — cancelling pending end-of-session debounce")
                callEndedDebounceTask?.cancel()
                callEndedDebounceTask = nil
            }

            // Skip if user is already recording — no notification needed,
            // they're committed.
            let alreadyRecording = meetingRecorder.isRecording
                || meetingRecorder.isStarting
                || recorder.isRecording
            if alreadyRecording {
                NSLog("[CallDetect] %@ detected but already recording — skip", callName)
                return
            }

            // A call the person stopped by hand neither starts itself nor
            // announces itself again until it is over (MeetingAutoStartGate).
            if MeetingAutoStartGate.shared.isHeld(callName) {
                NSLog("[CallDetect] %@ was stopped by hand — no card until the call is over", callName)
                return
            }

            // Pure state-machine: decides notify vs suppress. Single source of
            // truth replaces the old autoInFlight + didAutoStartRecording locks.
            let autoStart = AppSettings.shared.callsAutoStartEnabled
            let (newSession, decision) = CallSessionMachine.onDetect(
                name: callName,
                current: currentCallSession,
                autoStartEnabled: autoStart
            )
            currentCallSession = newSession

            switch decision {
            case .suppressDuplicate:
                NSLog("[CallDetect] %@ already announced this session — suppress (1 call = 1 notify)", callName)
                return
            case .suppressBecauseDeclined:
                NSLog("[CallDetect] %@ user declined recording for this session — suppress (no auto-restart)", callName)
                return
            case let .fireNotify(name, armCountdown):
                // ITER-035-followup (2026-05-12) — outer per-app cooldown.
                // CallSessionMachine de-dupes ONLY while the session is alive.
                // It clears after the 180s nil-debounce (when window-scan
                // stops seeing the meeting tab). If user tab-switches off the
                // meeting for > 3 min, next return = fresh session = new card.
                // Result: card flashes every time during a long meeting. We
                // suppress here regardless of session state if we already
                // showed the card for this name within the last 30 min.
                let cardCooldown: TimeInterval = 30 * 60
                if let lastFired = lastCallCardFiredAt[name],
                   Date().timeIntervalSince(lastFired) < cardCooldown {
                    NSLog("[CallDetect] %@ — card shown %.0f sec ago < %.0fs cooldown, suppress",
                          name, Date().timeIntervalSince(lastFired), cardCooldown)
                    return
                }
                lastCallCardFiredAt[name] = Date()

                // ITER-026 v2 — info-only "call detected" notification. Auto-start
                // is now governed by `MeetingAutoStartGate` via the fast tick
                // loop in `runMeetingAutoStartTick`. The gate requires
                // `frontmost + fullscreen` sustained for 10 seconds before
                // firing so a leftover Meet tab can never trigger a recording.
                NotificationService.shared.postCallDetected(appName: name, autoStart: armCountdown)
                if armCountdown {
                    NSLog("[CallDetect] %@ detected — gate now monitoring for sustained signal (10s frontmost+fullscreen)", name)
                }
            }
        } else {
            // ITER-026 — callContext=nil after multi-window scan = NO call
            // window visible anywhere on screen. We do NOT auto-stop the
            // recording on this signal alone. User explicit feedback
            // 2026-05-02: "то что сейчас в окне нету записи, это не значит,
            // что записи нет — есть еще другие факторы (звук), которые
            // говорят что запись идёт".
            //
            // Recording stop responsibilities now sit cleanly in two places:
            //   - `MeetingRecorder.armSilenceGuard` — stops when audioLevel <
            //     `silenceRMSThreshold` for `meetingSilenceStopMinutes` (10
            //     min default). That's the audio-truth signal.
            //   - `MeetingRecorder.armMaxDurationGuard` — hard cap (4h
            //     default).
            // Window-scan loss only resets the call-session state machine so
            // a new call with the same app name later isn't suppressed as a
            // duplicate. We schedule a generous 60s grace period for that
            // reset so a momentary window-list flicker doesn't fragment the
            // session.
            guard currentCallSession != nil else { return }
            guard callEndedDebounceTask == nil else {
                NSLog("[CallDetect] Session-end grace already armed — ignoring duplicate nil transition")
                return
            }
            NSLog("[CallDetect] No call window across all desktops — arming 60s session-end grace (no recording stop)")
            callEndedDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { return }
                self.currentCallSession = CallSessionMachine.onSessionEnd(self.currentCallSession)
                self.callEndedDebounceTask = nil
                NSLog("[CallDetect] Session cleared after 60s grace (recording untouched — silence guard owns stop)")
            }
        }
    }

    /// The card can stop the current recording, but a stale tap cannot start one.
    func stopMeetingFromCard() {
        guard meetingRecorder.isRecording || meetingRecorder.isStarting else { return }
        meetingRecorder.lastError = nil
        systemAudioCapture.lastError = nil
        stopMeetingRecording(reason: "card-tap-stop")
    }

    /// Toggle meeting recording (mic + system audio together → transcription).
    func toggleMeetingRecording() {
        if meetingRecorder.isRecording || meetingRecorder.isStarting {
            // Clear stale error so UI updates cleanly on retry
            meetingRecorder.lastError = nil
            systemAudioCapture.lastError = nil
            stopMeetingRecording(reason: "user-toggle")
        } else {
            // No reset here: a start clears both errors itself once it goes
            // ahead, and a reset queued before a refusal erased the refusal
            // a run-loop turn later (step-1 review #10).
            startMeetingRecording()
        }
    }

    private func startMeetingRecording() {
        // MeetingRecorder handles mic + system audio in parallel.
        // Errors surface via meetingRecorder.lastError (shown in popover) —
        // the practice's refusal too, when it has the microphone.
        // ITER-026 v2 — `manualMode: true` because this path is the user's
        // explicit RECORD action (menu bar / hotkey). No silence/maxDuration
        // auto-stops; just a 2h heartbeat card.
        // TASK-26 — the $5 plan has no meetings, unless the user has a key of their own that works for them.
        guard ScreenAndCalls.callsAreOpen else {
            meetingRecorder.lastError = ScreenAndCalls.meetingsClosed
            return
        }
        let sessionStart = Date()
        guard meetingRecorder.start(manualMode: true, ask: PermissionAsk()) else { return }
        NSLog("[MetaWhisp] ▶️ Meeting recording start requested (manual mode)")
        // ITER-083 — a hand on the record button names no meeting: no event
        // is attached, whatever the calendar shows.
        currentRecording = RecordingContext.manual(startedAt: sessionStart)

        // Calendar-based auto-stop was REMOVED 2026-04-29 — meetings routinely
        // overrun their scheduled end (a 30-min meeting going 50 min is normal),
        // and the 5-minute buffer kept firing premature stops. The silence
        // detector (1 min < 0.025 RMS) handles "meeting actually ended" much
        // more reliably without depending on calendar accuracy. callEnded
        // debounce + maxDuration cap remain as the other safety nets.
        calendarHardStopTask?.cancel()
        calendarHardStopTask = nil
    }

    /// ITER-083 — the recap of a meeting that was just processed, once: a
    /// meeting the app ended by itself is processed when its join window has
    /// passed, so its recap waits for that too. Dictations get none.
    func scheduleMeetingRecap(_ conversationId: UUID) {
        guard AppSettings.shared.meetingRecapNotifications else { return }
        var desc = FetchDescriptor<Conversation>(predicate: #Predicate { $0.id == conversationId })
        desc.fetchLimit = 1
        guard (try? ModelContext(historyService.modelContainer).fetch(desc))?.first?.source == "meeting" else { return }
        // Long enough for the extractors the close just started to populate.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            self?.fireMeetingRecap(for: conversationId)
        }
    }

    /// ITER-012: builds the per-meeting recap notification ~8s after the meeting
    /// is processed. By that point StructuredGenerator + extractors have usually finished;
    /// even if title/overview are still empty we send a minimal recap with counts.
    /// Click → opens Library tab.
    private func fireMeetingRecap(for conversationId: UUID) {
        let ctx = ModelContext(historyService.modelContainer)

        // Look up the conversation.
        var convDesc = FetchDescriptor<Conversation>(
            predicate: #Predicate { $0.id == conversationId }
        )
        convDesc.fetchLimit = 1
        let conv = (try? ctx.fetch(convDesc))?.first

        // Tasks linked to this conversation, and its drafts (FEAT-0005: suggestions the card offers with ✓ / ✗).
        let split = MeetingRecapState.tasks(for: conversationId, in: ctx)
        let taskCount = split.actionItems.count

        // Memories linked.
        let memDesc = FetchDescriptor<UserMemory>(
            predicate: #Predicate { $0.conversationId == conversationId && !$0.isDismissed }
        )
        let memories = (try? ctx.fetch(memDesc)) ?? []
        let memoryCount = memories.count

        // Title priority: CALENDAR EVENT first (when CalendarReader linked the
        // meeting to an EKEvent), else LLM summary title. User wants the
        // calendar-event name as primary — the LLM "Acme Chat Updates" /
        // "Quick note" fallbacks were noise compared to the actual event.
        let title: String = {
            if let cal = conv?.calendarEventTitle?.trimmingCharacters(in: .whitespaces),
               !cal.isEmpty {
                return cal
            }
            return conv?.title ?? ""
        }()
        let overview = conv?.overview ?? ""

        // Transcript = concatenation of HistoryItems for this conversation.
        let histDesc = FetchDescriptor<HistoryItem>(
            predicate: #Predicate { $0.conversationId == conversationId }
        )
        let hist = (try? ctx.fetch(histDesc)) ?? []
        let transcript = hist.sorted(by: HistoryItem.inRecordingOrder)
            .map { $0.text }.joined(separator: "\n\n")

        let durationSec: Double = {
            if let finished = conv?.finishedAt, let started = conv?.startedAt {
                return finished.timeIntervalSince(started)
            }
            return 0
        }()

        // ─── RECAP DURATION GATE ─────────────────────────────────────────
        // Skip only if duration < 60s (ghost auto-start/stop loops). Fallback
        // titles ("Meeting" / "Quick note") used to suppress here too — that
        // was wrong: user wants to see SOMETHING after every real call, even
        // if the LLM didn't have enough text to invent a great title.
        // Always surface the recap, trust the user to glance at it.
        guard durationSec >= 60 else {
            NSLog("[MeetingRecap] suppressed — duration %.0fs below 60s threshold", durationSec)
            return
        }
        // ───────────────────────────────────────────────────────────────────

        // Surface: in-app Recap popup (if the toggle is on). The previous
        // "macOS banner + recap window" pair double-notified the user about
        // the same event and was the loudest visual overlap in the top-right
        // corner — dropped per ITER-026 unification. The Recap window itself
        // is the canonical surface for finished meetings.
        if AppSettings.shared.meetingRecapPopupEnabled, let conv {
            let actionItems = split.actionItems
            let memoryRows: [MeetingRecapState.MemoryRow] = memories.map { m in
                MeetingRecapState.MemoryRow(
                    id: m.id, kind: m.kind, subject: m.subject,
                    characterization: m.characterization, content: m.content
                )
            }

            // Decode StructuredGenerator's structured fields (ITER-021).
            // These ARE generated and saved to ZCONVERSATION but recap UI
            // wasn't reading them — leaving the popup with just ABOUT and
            // huge empty space. See `MeetingRecapState.Payload` doc for
            // 2026-05-01 user report.
            let participants: [String] = {
                // Calendar attendees first (objective list from EKEvent),
                // fall back to LLM-extracted participants from transcript.
                if let raw = conv.calendarAttendeesJSON,
                   let names = Self.decodeStringArray(raw), !names.isEmpty {
                    return names
                }
                if let raw = conv.participantsJSON,
                   let names = Self.decodeStringArray(raw) {
                    return names
                }
                return []
            }()
            let decisions = (conv.decisionsJSON.flatMap(Self.decodeStringArray)) ?? []
            let nextSteps = (conv.nextStepsJSON.flatMap(Self.decodeStringArray)) ?? []

            let payload = MeetingRecapState.Payload(
                conversationId: conversationId,
                emoji: conv.emoji,
                title: title.isEmpty ? "Meeting" : title,
                overview: overview,
                durationSec: durationSec,
                language: AppSettings.shared.transcriptionLanguage,
                calendarEventTitle: conv.calendarEventTitle,
                participants: participants,
                decisions: decisions,
                nextSteps: nextSteps,
                actionItems: actionItems,
                drafts: split.drafts,
                memories: memoryRows,
                transcript: transcript
            )
            MeetingRecapState.shared.present(payload)
            NSLog("[MeetingRecap] presented conv %@ — %.0fs meeting, title %d chars, overview %d chars, decisions=%d nextSteps=%d participants=%d tasks=%d drafts=%d memories=%d", conversationId.uuidString.prefix(8) as CVarArg, durationSec, title.count, overview.count, decisions.count, nextSteps.count, participants.count, taskCount, split.drafts.count, memoryCount)
            NSLog("[MeetingRecap] presented — %.0fs meeting, %d action item(s), %d memory row(s), %d decision(s), %d next step(s)", durationSec, actionItems.count, memoryRows.count, decisions.count, nextSteps.count)
            NSLog("[MeetingRecap] recap shown: %.0fs meeting, %d transcript chars, %d task(s), %d memory row(s)", durationSec, transcript.count, actionItems.count, memoryRows.count)
        }

        // Per-meeting Obsidian markdown via new ITER-035 v2 exporter.
        // Self-contained — no-op if Obsidian sync isn't enabled (the exporter
        // bails inside `vaultURL()` when the path is unset/missing).
        // NB: 2026-05-12 — replaced `MeetingObsidianWriter.shared.write(...)`
        // which wrote to legacy flat `Meetings/<date> · <title>.md` layout.
        // Calendar-event-notes patch is deferred to a follow-up — the new
        // exporter doesn't touch EKEventStore yet.
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.obsidianExporter.exportConversation(conversationId)
        }
    }

    /// Switches the main window to the Library → Conversations tab and
    /// surfaces the matching conversation. Called by the Recap popup's
    /// "Open in Library" button. Uses the existing `openConversation`
    /// notification (defined in `MainWindowController`) for deep-linking.
    func openConversationInLibrary(id: UUID) {
        mainWindow.open(
            coordinator: coordinator,
            modelManager: modelManager,
            modelPreparer: modelPreparer,
            recorder: recorder,
            historyService: historyService,
            projectAggregator: projectAggregator,
            initialTab: .library
        )
        // Slight delay so the Library view has time to mount before we tell
        // it which conversation to expand.
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            NotificationCenter.default.post(
                name: .openConversation,
                object: id
            )
        }
    }

    /// Stops the active meeting recording. The `reason` is logged so
    /// post-mortems can tell apart user-tap, call change, silence guard,
    /// 2h heartbeat, etc. without guessing from log neighbours
    /// (ITER-028.1, 2026-05-06 — every previous "why did the recording
    /// stop after 86s" question required cross-grepping).

    /// Said before any transcription path — the BYOK paths save and return
    /// early — and from every stop path, including the one that discards: a
    /// transcript that reads complete must not hide that the user's side is
    /// missing, and a recording thrown away because the mic was down must not
    /// be thrown away silently (review rounds 6–11). The banner
    /// (`keepFinalizationNote`) stays until the next meeting; the card is the
    /// announcement. The words are `MicOutageReport`'s, so they are tested.
    private func reportMicOutageIfAny(_ capture: MeetingRecorder.Capture, discarded: Bool = false) {
        let input = MicOutageReport.Input(
            outages: capture.outages, outageSeconds: capture.outageSeconds,
            micDownAtStop: capture.micDownAtStop, tapSamples: capture.tapSamples,
            noPermission: capture.micUnavailable == .noPermission,
            noInputDevice: capture.micUnavailable == .noInputDevice,
            silentRunSeconds: capture.micZeroRunSeconds, discarded: discarded,
            audioAtStop: capture.micAudioAtStop)
        guard input.outages > 0 || input.noPermission || input.noInputDevice
                || input.silentRunSeconds >= MicOutageReport.silentRunFloorSeconds else { return }
        NSLog("[MetaWhisp] mic report: %d outage(s) %.1fs, down at stop: %@, tap samples: %d, permission off: %@, no input device (known only for a mic that never produced): %@, silent run: %.0fs%@",
              input.outages, input.outageSeconds, input.micDownAtStop ? "yes" : "no", input.tapSamples,
              input.noPermission ? "yes" : "no", input.noInputDevice ? "yes" : "no", input.silentRunSeconds,
              discarded ? " (recording discarded by the silence sniff)" : "")
        guard let words = MicOutageReport.wording(input) else {
            NSLog("[MetaWhisp] mic report kept to the log — below the card floor, or nothing to fix")
            return
        }
        meetingRecorder.keepFinalizationNote(words.note, for: capture.generation)
        NSLog("[MetaWhisp] mic report surfaced: menu-bar note%@", (words.title != nil && words.body != nil) ? " + card" : " only")
        if let title = words.title, let body = words.body {
            MWNotificationStack.shared.push(MWNotification(kind: .micOutage, title: title, body: body, onTap: nil))
        }
    }

    /// TASK-26 (owner 2026-12-03) — meetings stopped being in force under a recording (`MeetingsClosedStop`). Asked
    /// again here, on the main actor: they may have come back since the change was seen.
    private func stopForClosedMeetings() {
        guard !AppSettings.shared.meetingsOn, meetingRecorder.isRecording else { return }
        stopMeetingRecording(reason: MeetingsClosedStop.reason)
    }

    private func stopMeetingRecording(reason: String) {
        NSLog("[MetaWhisp] ▶️ stopMeetingRecording reason=%@", reason)
        // ITER-083 — this recording's own snapshot, frozen before anything is
        // cleared and before the transcription task: the save reads only this.
        // ITER-083 — what this stop was decides what may start next, and
        // whether the meeting waits for a continuation before it is processed.
        let outcome = StopOutcome.of(stopReason: reason)
        // TASK-46 46.6 — with the call it held, read while the recorder still has this recording's generation.
        let recording = currentRecording?.stopped(at: Date(), outcome: outcome,
                                                  call: callWatch.meetingCall(generation: meetingRecorder.recordingGeneration))
        // A hand on the stop button ends this calendar event's auto-start for
        // good. Without it the retry restarted a meeting the owner had just
        // stopped, three times in four minutes while they were not on a call
        // (owner's report, 2026-09-22 18:31).
        if let eventID = recording?.occurrenceKey, outcome == .refusal {
            MeetingAutoStartGate.shared.decline(eventID: eventID)
        }
        // …and the call's window in front does not start it again either: the
        // owner's Meet, stopped by hand at 19:22:52, 19:30:40 and 19:32:43 on
        // 2026-10-20, started itself 2.5 min, 26 s and 13 s later.
        // TASK-46 — the stop is about this recording's call (owner D3: an event
        // waits for its own call). Held while the person stays in it, it starts
        // nothing again; held or not decides whether the event running now is
        // refused as well.
        if outcome == .refusal {
            let callKnown = callWatch.stoppedByHand(generation: meetingRecorder.recordingGeneration, at: Date())
            MeetingAutoStartGate.shared.stoppedByHand(callKnown: callKnown)
        }
        // The app's own end: the window left in front (a tab open after the
        // call) must not record itself again 14 s later (2026-11-04 13:16).
        if outcome == .ended { MeetingAutoStartGate.shared.endedByApp() }
        // TASK-28 — whether the app started this recording, read before the flag is cleared below.
        let startedByApp = didAutoStartRecording
        // Reset auto-detect flag — any follow-up manual recording starts from a clean slate.
        // Without this a subsequent manual recording would be auto-stopped on the next call-end event.
        didAutoStartRecording = false
        autoRecordCountdownTask?.cancel()
        autoRecordCountdownTask = nil
        // ITER-028.2 — clear the baseline so the next recording captures its
        // own; the snapshot above goes to the save.
        currentRecording = nil

        // Mark the active call session as user-declined, so its card is not
        // announced again; the gate's hold above is what keeps the recording
        // from starting itself. Cleared by the 60s session-end grace timer in
        // `handleCallContext`.
        if currentCallSession != nil {
            currentCallSession = CallSessionMachine.onUserStopped(currentCallSession)
            NSLog("[CallDetect] stopMeetingRecording — marked session declined for %@",
                  currentCallSession?.name ?? "(none)")
        }
        // Clear pending callEnded debounce + calendar hard stop — they're stale
        // now that recording is ending.
        callEndedDebounceTask?.cancel()
        callEndedDebounceTask = nil
        calendarHardStopTask?.cancel()
        calendarHardStopTask = nil

        // What the live hints heard during the meeting. It is the log line of
        // the meeting only: the saved transcript comes from the dual-stream
        // pass over the whole recording, so that every line carries its
        // speaker. Nil means the hints were off, or nothing was recorded.
        let liveResult = liveMeetingAdvisor.finalize()

        // 2026-05-31 — the saved transcript now always comes from the full-buffer
        // dual-stream pass below (per-channel, Me:/Them: labels), so the live
        // advisor's tail snapshot is no longer needed for persistence.
        // Counted before the recorder stops, so the lease goes from recording
        // straight to transcribing and never reads idle in between.
        leaseTracker.meetingTranscriptionStarted()
        let capture = meetingRecorder.stop()
        if reason == MeetingsClosedStop.reason {
            meetingRecorder.keepFinalizationNote(ScreenAndCalls.meetingsClosed, for: capture.generation)
        }
        let micSamples = capture.mic
        let sysSamples = capture.system
        NSLog("[MetaWhisp] Meeting stopped: mic=%d samples, system=%d samples",
              micSamples.count, sysSamples.count)

        guard micSamples.count + sysSamples.count > 16000 else { // > 1 second total
            NSLog("[MetaWhisp] Meeting recording too short, discarding")
            leaseTracker.meetingTranscriptionFinished()
            return
        }
        // TASK-28 — a recording the app started that heard nothing is not saved: no empty meeting, no recap, and
        // its event is not marked recorded, so it may be tried again while its call is in front.
        if EmptyMeetingRule.shouldDiscard(autoStarted: startedByApp, peakRMS: capture.peakRMS) {
            NSLog("[MetaWhisp] Meeting heard nothing (loudest %.4f < %.4f RMS) — not saved; its event may be tried again",
                  capture.peakRMS, MeetingRecorder.silenceRMSThreshold)
            reportMicOutageIfAny(capture, discarded: true)
            leaseTracker.meetingTranscriptionFinished()
            return
        }
        // ITER-083 — something was captured and goes to the save: this
        // occurrence is recorded, and its retry (for a start that captured
        // nothing) does not fire again.
        // Counted on what was delivered: a mic outage pads its timeline with
        // silence, which is no capture.
        if let eventID = recording?.occurrenceKey, capture.deliveredSamples > 16000 {
            MeetingAutoStartGate.shared.recordingSaved(eventID: eventID)
        }

        reportMicOutageIfAny(capture)

        let saveToken = UUID()
        if let recording { meetingSavesInFlight[saveToken] = recording }
        Task {
            defer { self.leaseTracker.meetingTranscriptionFinished() }
            defer { self.meetingSavesInFlight[saveToken] = nil }
            // ITER-054 — BYOK Deepgram (optional): one diarized pass on the
            // user's own key. Real speaker labels, 1× cost on THEIR Deepgram
            // account, no engine needed, no Pro-quota booking (never touches
            // our worker). Any failure falls through to the Whisper dual-stream
            // below — this path can only add quality, never lose a meeting.
            let deepgramKey = AppSettings.shared.deepgramKey
            if !deepgramKey.isEmpty {
                let dgStart = CFAbsoluteTimeGetCurrent()
                do {
                    let text = try await DeepgramMeetingTranscriber()
                        .transcribe(mic: micSamples, system: sysSamples, apiKey: deepgramKey,
                                    language: TranscriptionLanguageResolver.resolveLanguage(AppSettings.shared.transcriptionLanguage))
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { throw DeepgramMeetingTranscriber.DGError.emptyTranscript }
                    let duration = Double(max(micSamples.count, sysSamples.count)) / 16000.0
                    self.persistMeetingTranscript(fullText: trimmed, duration: duration,
                                                  elapsed: CFAbsoluteTimeGetCurrent() - dgStart, recording: recording)
                    NSLog("[MetaWhisp] ✅ Meeting transcribed via Deepgram BYOK: %.0fs audio in %.1fs",
                          duration, CFAbsoluteTimeGetCurrent() - dgStart)
                    return
                } catch {
                    NSLog("[MetaWhisp] ⚠️ Deepgram BYOK failed (%@) — falling back to Whisper dual-stream",
                          error.localizedDescription)
                }
            }

            // Same bargain on a different provider, tried after Deepgram
            // because Deepgram is generally available and this model is in
            // public preview — and a preview model is exactly what took the
            // vision path down this month when Groq withdrew llama-4. Failure
            // falls through to the Whisper dual-stream below, same as above.
            let geminiKey = AppSettings.shared.geminiKey
            if !geminiKey.isEmpty {
                let gStart = CFAbsoluteTimeGetCurrent()
                NSLog("[MetaWhisp] Gemini BYOK: sending %.0fs audio in %d slice(s)", Double(max(micSamples.count, sysSamples.count)) / 16000.0, GeminiMeetingTranscriber.sliceRanges(totalSamples: max(micSamples.count, sysSamples.count)).count)
                do {
                    let text = try await GeminiMeetingTranscriber()
                        .transcribe(mic: micSamples, system: sysSamples, apiKey: geminiKey)
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        throw GeminiMeetingTranscriber.GeminiError.emptyTranscript
                    }
                    let duration = Double(max(micSamples.count, sysSamples.count)) / 16000.0
                    self.persistMeetingTranscript(fullText: trimmed, duration: duration,
                                                  elapsed: CFAbsoluteTimeGetCurrent() - gStart, recording: recording)
                    NSLog("[MetaWhisp] ✅ Meeting transcribed via Gemini BYOK: %.0fs audio in %.1fs",
                          duration, CFAbsoluteTimeGetCurrent() - gStart)
                    return
                } catch {
                    NSLog("[MetaWhisp] ⚠️ Gemini BYOK failed (%@) — falling back to Whisper dual-stream",
                          error.localizedDescription)
                }
            }

            // A4 — the engine in use, from the coordinator (its one owner), at
            // the start and again at every chunk and every retry through the
            // same source: Pro ending or coming back while the meeting is
            // transcribed changes it, and the engine switch unloads the
            // on-device one under a meeting that kept it. Waiting for an
            // engine being got ready is shared by the whole meeting.
            let engines = coordinator.engineSource(waitingAtMost: coordinator.engineWaitLimit)
            guard let engine = await engines() else {
                let mode = coordinator.meetingUsesCloud ? "Cloud" : "On-device"
                // The buffers are locals here and this `return` used to be the
                // end of them (audit, P1). Keep the audio, and say where.
                let saved = self.rescueMeetingAudio(mic: micSamples, system: sysSamples,
                                                    reason: "meeting transcribe: engine not ready")
                coordinator.lastError = TranscriptionCoordinator.meetingNotTranscribed(
                    cloudDictationOnly: coordinator.usesCloud && !coordinator.meetingUsesCloud,
                    meetingUsesCloud: coordinator.meetingUsesCloud, savedAt: saved.mic ?? saved.system)
                NSLog("[MetaWhisp] ❌ Meeting transcribe: engine not ready (%@)", mode)
                return
            }

            let startTime = CFAbsoluteTimeGetCurrent()
            NSLog("[MetaWhisp] Meeting finalize via %@: mic %.0fs, system %.0fs", engine.name, Double(micSamples.count) / 16000.0, Double(sysSamples.count) / 16000.0)
            // 2026-05-31 — ALWAYS save via the per-channel dual-stream pass so the
            // stored transcript carries Me:/Them: speaker labels ("who said what").
            // The live hints heard the meeting line by line while it ran, but the
            // saved transcript comes from the dual-stream pass over the whole
            // recording. Cost: re-transcribes both channels at finalize (~2×) —
            // accepted trade for speaker accuracy.
            // (`assembleMeetingTranscriptFromLive` is now dormant; kept as fallback.)
            if let live = liveResult {
                NSLog("[MetaWhisp] Meeting: the live hints heard %d lines; saving via dual-stream for Me/Them labels", live.partialCount)
            }
            let refusal = MeetingRefusal()
            let dual = await Self.transcribeMeetingDualStream(mic: micSamples, system: sysSamples, engine: engines,
                                                              meeting: capture.meeting, refused: { refusal.words = $0 },
                                                              saveRecovery: { chunk in
                let kept = TranscriptionCoordinator.saveSamplesAsWav(chunk)
                if kept == nil { refusal.keptAll = false }
                return kept
            })

            let elapsed = CFAbsoluteTimeGetCurrent() - startTime
            let duration = Double(max(micSamples.count, sysSamples.count)) / 16000.0

            guard !dual.text.isEmpty else {
                // AUD-002 / ITER-060.5 — name the REAL cause: failed chunks,
                // a mic that captured nothing (its start failure is swallowed
                // into micOnlyMode), or genuine silence. Blaming the user's
                // speech for a dead mic sent the founder chasing the wrong bug
                // on 2026-08-10.
                // The tap's own count from THIS meeting's snapshot: timeline
                // silence would make an empty capture look like a quiet one,
                // and the recorder's live fields may already belong to the
                // next meeting.
                let reason = MeetingRecorder.emptyTranscriptReason(
                    failedChunks: dual.failedChunks,
                    micSamples: capture.tapSamples,
                    systemSamples: sysSamples.count,
                    micPeakWasZero: capture.micChannelWasSilent
                )
                // TASK-26 — refused by the plan: its words, not the count of segments.
                meetingRecorder.reportFinalization(
                    error: refusal.words.map { Self.meetingRefusedLine($0, keptAll: refusal.keptAll) } ?? reason.userMessage,
                    for: capture.generation)
                NSLog("[MetaWhisp] ❌ Meeting empty — %@ (mic=%d samples, system=%d samples, failedChunks=%d)",
                      "\(reason)", micSamples.count, sysSamples.count, dual.failedChunks)
                return
            }

            // A dead mic does NOT produce an empty meeting — the other side
            // still arrives through the system channel, so the guard above
            // never fires and a Them:-only transcript saves as if complete.
            // That is exactly what happened on 2026-08-12 and nobody was told.
            if capture.micChannelWasSilent {
                meetingRecorder.reportFinalization(
                    error: MeetingRecorder.EmptyTranscriptReason.micDeliveredSilence.userMessage,
                    for: capture.generation)
                NSLog("[MetaWhisp] ⚠️ Meeting saved WITHOUT your side — mic channel was digital silence (%d samples)",
                      micSamples.count)
            }

            // AUD-002 — partial success: mark the saved transcript incomplete so a
            // dropped chunk is never hidden behind an apparently complete meeting.
            let fullText = DualStreamMerger.markIncomplete(dual.text, failedChunks: dual.failedChunks)
            if dual.failedChunks > 0 {
                meetingRecorder.reportFinalization(
                    error: refusal.words.map { Self.meetingRefusedLine($0, keptAll: refusal.keptAll) }
                        ?? "⚠️ \(dual.failedChunks) segment(s) couldn't be transcribed — saved transcript is incomplete",
                    for: capture.generation)
                NSLog("[MetaWhisp] ⚠️ Meeting saved with %d failed chunk(s) — marked incomplete", dual.failedChunks)
            }
            // Saved BEFORE the quota is booked. The booking is a network POST
            // that retries for up to ~51s, and it used to be awaited first —
            // so a finished transcript sat in memory, unsaved, for the whole
            // of it, and a quit or a crash in that window took it (audit, P1).
            // Booking cannot fail the meeting; losing the meeting can.
            self.persistMeetingTranscript(fullText: fullText, duration: duration, elapsed: elapsed,
                                          recording: recording)

            // ITER-054 — book the meeting's quota ONCE, by wall-clock length,
            // for what the Pro proxy transcribed of it (chunks went out
            // count_usage=false): each chunk by the engine that transcribed it
            // (A4), never the engine the meeting began on. On-device (WhisperKit)
            // and free-tier BYOK chunks never touch the worker and book nothing.
            let minutes = dual.booking.minutes(forMeetingOf: duration)
            if minutes > 0 {
                await LicenseService.shared.logMeetingUsage(minutes: minutes)
            }
            NSLog("[MetaWhisp] ✅ Meeting transcribed: %.0fs audio → %d words in %.1fs", duration, fullText.split(separator: " ").count, elapsed)
        }
    }

    /// Pseudo-diarized re-transcribe: mic and system audio go through Whisper
    /// in two SEPARATE passes, then segments are merged by timestamp and
    /// rendered with `Me:` / `Them:` prefixes. Reference adaptation of
    /// multichannel per-channel speaker labels — Whisper has no multichannel
    /// mode, so we run the two channels through it independently. mic and
    /// system samples are NEVER summed, so cross-channel mix-in artifacts
    /// (e.g. system browser audio leaking into mic transcript as "AYA Google")
    /// are physically impossible.
    ///
    /// Cost: ~2× the old single-mix path (transcribes mic + system separately).
    /// Whichever side is empty (no system audio in mic-only mode) produces
    /// zero chunks → zero spend on that side.
    ///
    /// Sequential, not parallel — the engine instance is shared and Whisper
    /// transcribe is not guaranteed to be safe under concurrent calls. Latency
    /// = mic-pass + system-pass.
    ///
    /// `engine` is asked for the engine at every chunk and every retry (A4,
    /// `TranscriptionCoordinator.engineSource`); `saveRecovery` keeps a chunk
    /// that failed — the Recovery folder in the app, a test's own in tests.
    /// `booking`: both channels' chunks, each by the engine that transcribed it.
    static func transcribeMeetingDualStream(
        mic: [Float],
        system: [Float],
        engine: @escaping @MainActor () async -> (any TranscriptionEngine)?,
        meeting: UUID? = nil,
        refused: @escaping @MainActor (String) -> Void = { _ in },
        saveRecovery: @escaping @MainActor ([Float]) -> URL? = { TranscriptionCoordinator.saveSamplesAsWav($0) }
    ) async -> (text: String, failedChunks: Int, booking: MeetingBooking) {
        // ITER-054 — bill the meeting ONCE by its real LENGTH, not by summing
        // both channels. Both passes transcribe un-metered (countUsage: false);
        // the caller (applyMeetingStop) books the meeting's wall-clock minutes a
        // single time — in the share the Pro proxy transcribed (`booking`). This
        // bills "1h meeting = 60 min", independent of who talked or how much (a
        // listening-only call bills the full hour too).
        let micResult = await transcribeStreamChunked(samples: mic, engine: engine, speaker: .me, countUsage: false,
                                                      meeting: meeting, refused: refused, saveRecovery: saveRecovery)
        let sysResult = await transcribeStreamChunked(samples: system, engine: engine, speaker: .them, countUsage: false,
                                                      meeting: meeting, refused: refused, saveRecovery: saveRecovery)
        let merged = DualStreamMerger.mergeStreams(mic: micResult.segments, system: sysResult.segments)
        // ITER-060: cross-segment cleanup — echo duplicates (speakers → mic
        // bleed re-transcribed as «Me:»), consecutive-identical decoder loops,
        // foreign-language fragments. Every drop is logged for recovery.
        let sanitized = MeetingTranscriptSanitizer.sanitize(merged)
        NSLog("[MetaWhisp] sanitize: %d dropped — %d consecutive-duplicate, %d cross-channel-echo, %d foreign-language-fragment", sanitized.dropped.count, sanitized.dropped.filter { $0.reason == "consecutive-duplicate" }.count, sanitized.dropped.filter { $0.reason == "cross-channel-echo" }.count, sanitized.dropped.filter { $0.reason.hasPrefix("foreign-language-fragment") }.count)
        for drop in sanitized.dropped {
            NSLog("[MetaWhisp] 🧹 sanitize: dropped (%@) — %d chars from %@", drop.reason, drop.segment.text.count, drop.segment.speaker == .me ? "me" : "them")
            SuspectTranscriptLog.append(drop.segment.text, reason: drop.reason,
                                        context: drop.segment.speaker == .me ? "Me merged" : "Them merged")
        }
        let failedChunks = micResult.failedChunks + sysResult.failedChunks
        NSLog("[MetaWhisp] Meeting dual-stream: mic=%d segments, system=%d segments → %d merged, %d after sanitize (%d failed chunks)",
              micResult.segments.count, sysResult.segments.count, merged.count, sanitized.kept.count, failedChunks)
        return (DualStreamMerger.renderTranscript(sanitized.kept), failedChunks, micResult.booking + sysResult.booking)
    }

    /// Transcribe ONE channel (mic or system) into per-chunk StreamSegments.
    /// Phase A wins preserved: silence-boundary chunk cuts + VAD trim per chunk.
    /// Each surviving chunk produces one StreamSegment whose start/end seconds
    /// reflect the chunk's position in the original buffer (for downstream
    /// time-sorted merge with the other channel).
    /// Longest meeting chunk the finalize pass will send in one request.
    ///
    /// Was 300. Paired with a flat 60-second request budget that had no idea
    /// how much audio it was carrying, that produced chunks nothing could
    /// deliver: on 2026-08-24 a 167.9s, a 104.8s and a 149.4s chunk each failed
    /// twice at the 60-second mark and were dropped from a saved transcript.
    /// Chunks up to about 130s were coming back fine that same morning.
    ///
    /// Lowered so a single bad minute of network costs less of the call, and
    /// pinned against the request budget by `MeetingChunkBudgetTests` so the
    /// two constants can no longer drift apart unnoticed.
    static let meetingTargetChunkSec = 150

    /// TASK-26 — what the plan refused of a meeting, as its chunks ran: the server's words, and whether every chunk's
    /// audio was kept.
    @MainActor private final class MeetingRefusal {
        var words: String?
        var keptAll = true
    }

    /// A meeting the plan refused, or refused a part of: why, and that its audio is kept — said only when it all is.
    static func meetingRefusedLine(_ words: String, keptAll: Bool) -> String {
        keptAll ? "\(words) The recording is kept in the Recovery folder." : words
    }

    static func transcribeStreamChunked(
        samples: [Float],
        engine: @escaping @MainActor () async -> (any TranscriptionEngine)?,
        speaker: Speaker,
        countUsage: Bool,
        meeting: UUID? = nil,
        refused: @escaping @MainActor (String) -> Void = { _ in },
        saveRecovery: @escaping @MainActor ([Float]) -> URL? = { TranscriptionCoordinator.saveSamplesAsWav($0) }
    ) async -> (segments: [StreamSegment], failedChunks: Int, booking: MeetingBooking) {
        guard !samples.isEmpty else { return ([], 0, MeetingBooking()) }
        // TASK-54 — an answer without phrase times (gpt-transcribe on the user's own OpenAI key) is one line per chunk,
        // so there each chunk is a turn: the channel is cut at its long silences instead of near every 150 s. Without
        // an engine yet, today's chunks (each chunk asks again and fails as before).
        let timed = await engine()?.answersWithPhraseTimes(countUsage: countUsage) ?? true
        let turnByTurn = !timed
        let pieces = turnByTurn
            ? AppDelegate.splitAtLongSilences(samples: samples, maxChunkSec: Self.meetingTargetChunkSec)
            : AppDelegate.splitOnSilenceBoundaries(samples: samples, targetChunkSec: Self.meetingTargetChunkSec,
                                                   searchWindowSec: 15)
        let chunks = MeetingSpan.cutAtParts(pieces)
        let label = speaker == .me ? "Me" : "Them"

        var segments: [StreamSegment] = []
        // AUD-002 — count chunks that fail every retry so the caller can mark the
        // saved transcript incomplete instead of presenting a partial as full.
        var failedChunks = 0
        // ITER-054, A4 — each chunk an engine transcribed, by that engine's way:
        // what the meeting books.
        var booking = MeetingBooking()
        var offsetSamples = 0
        for (i, rawChunk) in chunks.enumerated() {
            let chunkStartSec = Double(offsetSamples) / 16000.0
            let chunkEndSec = Double(offsetSamples + rawChunk.count) / 16000.0
            // TASK-26 — the chunk's place in its meeting: the proxy counts the meeting by its length once.
            let span = MeetingSpan.of(meeting: meeting, from: offsetSamples, to: offsetSamples + rawChunk.count)
            offsetSamples += rawChunk.count

            // VAD trim — strip leading/trailing silence so Whisper has less
            // material to hallucinate over. TR-8: keep the lead offset so the
            // utterance timestamps below stay anchored to the RAW chunk position.
            let (chunk, leadOffsetSamples) = AppDelegate.trimSilenceEdges(samples: rawChunk)
            let leadSec = Double(leadOffsetSamples) / 16000.0

            // ITER-060.4 — cut interior silence (>2s gaps) before the decoder:
            // long quiet stretches are the substrate Whisper hallucinates over
            // («Продолжение следует…», word loops; the mostly-silent channel
            // measured 2.2× the garbage). Every utterance timestamp below is
            // mapped BACK to the original timeline via cutResult.map, so the
            // Me/Them merge and the echo-dedup windows stay correct.
            let cutResult = MeetingAudioSilenceCutter.cut(samples: chunk)
            let decodeSamples = cutResult.samples
            if decodeSamples.count != chunk.count {
                NSLog("[MetaWhisp] ✂️ %@ chunk %d: cut %.1fs interior silence (%.1fs → %.1fs)",
                      label, i + 1,
                      Double(chunk.count - decodeSamples.count) / 16000.0,
                      Double(chunk.count) / 16000.0,
                      Double(decodeSamples.count) / 16000.0)
            }

            let rms = TranscriptionCoordinator.calculateRMS(decodeSamples)
            NSLog("[MetaWhisp] Meeting %@ chunk %d/%d: %d→%d samples after trim+cut, RMS=%.4f",
                  label, i + 1, chunks.count, rawChunk.count, decodeSamples.count, rms)

            // TASK-54 — turn by turn a short reply ("Yes", 0.44 s, transcribed live) is a chunk of its own: under half a
            // second it still goes, or it would vanish; one 100 ms frame is the trim's own grain.
            let shortest = turnByTurn ? MeetingAudioSilenceCutter.frameSamples : 8000
            if decodeSamples.count < shortest || rms < 0.0005 {
                NSLog("[MetaWhisp] ⏭️  %@ chunk %d too quiet/short — skip", label, i + 1)
                continue
            }

            do {
                // ITER-060.3 — decode is ALWAYS auto when Settings say auto: a
                // hard per-channel pin (reverted here) blocked live language
                // switching mid-meeting (user decision 2026-08-08). Foreign
                // junk is handled post-merge by the language-profile filter in
                // MeetingTranscriptSanitizer instead.
                let lang = TranscriptionLanguageResolver.resolveLanguage(AppSettings.shared.transcriptionLanguage)
                // Brand glossary as prompt bias (BrandGlossary.canonicalNames).
                // Forwarded to Whisper as initial_prompt and to Deepgram as
                // keyterm (worker-side) — improves brand recognition (Brevo,
                // Claude, ChatGPT, etc.) in meeting transcripts.
                // Retry the transcribe up to 2× — a transient cloud/engine blip must
                // NOT silently drop this chunk from the SAVED meeting. The live path
                // could retry by not advancing its offset; this one-shot finalize pass
                // has no such safety net, so it retries here. (Code-review 2026-05-31.)
                let result: TranscriptionResult = try await { () async throws -> TranscriptionResult in
                    var attempt = 0
                    while true {
                        attempt += 1
                        do {
                            // ITER-054 — bill the meeting ONCE. The caller meters
                            // exactly one channel (mic normally; system only when
                            // mic produced nothing — muted/listening-only calls),
                            // so a dual-stream meeting costs 1× its length, not 2×.
                            // Both channels still transcribe — only quota accounting
                            // is single-channel.
                            // ITER-073.2 — a replay must not be billed again:
                            // the attempt that vanished may already have been
                            // transcribed and metered server-side.
                            // A4 — the engine in use for THIS attempt: Pro
                            // ending or coming back mid-meeting changes it, and
                            // the one an earlier chunk used may be unloaded by
                            // now. None in time: the attempt fails, and a chunk
                            // whose attempts all fail is kept below.
                            guard let engine = await engine() else { throw TranscriptionError.modelNotLoaded }
                            return try await MeetingSpan.$current.withValue(span) {
                                try await engine.transcribe(
                                    audioSamples: decodeSamples, language: lang,
                                    promptWords: TranscriptionLanguageResolver.enginePromptWords(language: lang),
                                    countUsage: MeetingChunkRetryPolicy.shouldMeter(
                                        attempt: attempt, callerWantsMetering: countUsage))
                            }
                        } catch {
                            NSLog("[MetaWhisp] ❌ Meeting %@ chunk %d transcribe attempt %d/2 failed: %@",
                                  label, i + 1, attempt, error.localizedDescription)
                            // TASK-26 — the plan's refusal is the same answer asked again.
                            if case TranscriptionError.planRefused = error { throw error }
                            if attempt >= 2 { throw error }
                            try? await Task.sleep(for: .milliseconds(800))
                        }
                    }
                }()
                // Booked by the engine that transcribed it — this chunk's own,
                // whatever text comes of it below (ITER-054, A4).
                booking.add(seconds: Double(rawChunk.count) / 16000.0, viaProProxy: result.viaProProxy)
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }

                // ITER-073.4 — strip the artifact, then judge what is left.
                // These two checks used to run on the raw chunk text and
                // `continue`, discarding a whole chunk of the call because an
                // artifact was spliced into it. See `MeetingChunkTextGate`.
                let decision = MeetingChunkTextGate.decide(text: text, rms: rms)
                guard case .keep(let text) = decision else {
                    guard case .drop(let reason) = decision else { continue }
                    NSLog("[MetaWhisp] ⚠️  %@ chunk %d: dropped as %@ (RMS=%.4f): '%@'",
                          label, i + 1, reason, rms, String(text.prefix(60)))
                    SuspectTranscriptLog.append(text, reason: reason, context: "\(label) chunk \(i + 1)")  // TR-12
                    continue
                }


                // ITER-026 — emit ONE StreamSegment per Whisper utterance, not
                // per chunk. Previously we collapsed every chunk's text into a
                // single 5-min segment with `startSec=chunkStartSec`,
                // `endSec=chunkEndSec`. Result: in the merged transcript, mic
                // and system streams alternated as 5-MINUTE BLOCKS instead of
                // interleaving by actual speech timing — "Me: <5 min monologue>
                // / Them: <5 min monologue>". User reported this as "опять
                // кривая неразборчивая хуйня" 2026-05-02.
                //
                // Whisper already gives us per-utterance start/end via
                // `result.segments` (TranscriptionResult.Segment). Use them.
                // Each Whisper segment becomes its own StreamSegment with
                // absolute timing = chunkStartSec + whisperSeg.start so the
                // merger interleaves at real-utterance grain.
                //
                // 2026-05-28: also strip mid-text hallucination artifacts
                // (DimaTorzok / «Субтитры создавал …» / «Продолжение
                // следует» / «Спасибо за просмотр») at the per-utterance
                // grain. Meeting path used to skip strip entirely — 14×
                // DimaTorzok in last 10 meetings traced to this gap.
                // Regression-pinned by `HallucinationStripTests`.
                let whisperSegments = result.segments
                if whisperSegments.isEmpty {
                    // Fallback for engines that don't populate segments —
                    // emit one segment covering the chunk (old behaviour).
                    // ITER-060: same stutter-loop collapse as the per-utterance path.
                    let collapsed = MeetingTranscriptSanitizer.collapseRepetitionLoops(text)
                    if collapsed != text {
                        NSLog("[MetaWhisp] 🔁 %@ chunk %d: collapsed repetition loop (%d → %d chars)", label, i + 1, text.count, collapsed.count)
                        SuspectTranscriptLog.append(text, reason: "repetition-collapsed", context: "\(label) chunk \(i + 1)")
                    }
                    let stripped = TranscriptionCoordinator.stripHallucinationTokens(collapsed)
                    if stripped.isEmpty {
                        NSLog("[MetaWhisp] 🧹 %@ chunk %d: emptied by strip (was %d chars)", label, i + 1, text.count)
                        SuspectTranscriptLog.append(text, reason: "strip-emptied", context: "\(label) chunk \(i + 1)")  // TR-12
                        continue
                    }
                    if stripped != text {
                        NSLog("[MetaWhisp] 🧹 %@ chunk %d: stripped hallucination (was %d → %d chars)", label, i + 1, text.count, stripped.count)
                    }
                    // Brand-name auto-correct (Brevo for unambiguous
                    // Cyrillic mangles). Conservative — see BrandGlossary
                    // header for rationale.
                    let cleanedText = BrandGlossary.applyCorrections(stripped)
                    // TR-8: this whole-chunk fallback covers the TRIMMED audio, which
                    // begins leadSec into the raw chunk — anchor it on the raw timeline
                    // like the per-utterance path (was chunkStartSec…chunkEndSec).
                    let fbStart = chunkStartSec + leadSec
                    // ITER-060.4: the fallback covers the whole trimmed chunk —
                    // its ORIGINAL duration, not the compressed decode length.
                    let fbEnd = min(chunkEndSec, fbStart + cutResult.map.originalDuration)
                    segments.append(StreamSegment(text: cleanedText, startSec: fbStart, endSec: fbEnd, speaker: speaker))
                } else {
                    for w in whisperSegments {
                        var rawUtterance = w.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !rawUtterance.isEmpty else { continue }
                        // ITER-060: collapse decoder stutter-loops («как как как
                        // как будет») BEFORE the gate, so real speech around a
                        // loop survives and the gate's repetition branch only
                        // fires on text that still loops after cleanup.
                        let collapsed = MeetingTranscriptSanitizer.collapseRepetitionLoops(rawUtterance)
                        if collapsed != rawUtterance {
                            NSLog("[MetaWhisp] 🔁 %@ chunk %d utt: collapsed repetition loop (%d → %d chars)", label, i + 1, rawUtterance.count, collapsed.count)
                            SuspectTranscriptLog.append(rawUtterance, reason: "repetition-collapsed", context: "\(label) chunk \(i + 1) utt")
                            rawUtterance = collapsed
                        }
                        // TR-5: drop only THIS utterance if Whisper decoded it with
                        // hallucination metrics (precision-first thresholds; the rest
                        // of the chunk's real utterances are kept). Logged with text
                        // so a meeting drop is at least recoverable from the log.
                        if let reason = TranscriptionConfidenceGate.rejectionReason(TranscriptionConfidenceGate.metrics(for: w), text: rawUtterance) {
                            NSLog("[MetaWhisp] 🎚️ %@ chunk %d utt: dropped (%@): '%@'", label, i + 1, reason, String(rawUtterance.prefix(80)))
                            SuspectTranscriptLog.append(rawUtterance, reason: reason, context: "\(label) chunk \(i + 1) utt")  // TR-12
                            continue
                        }
                        let stripped = TranscriptionCoordinator.stripHallucinationTokens(rawUtterance)
                        if stripped.isEmpty {
                            NSLog("[MetaWhisp] 🧹 %@ chunk %d utt: emptied by strip (was '%@')", label, i + 1, String(rawUtterance.prefix(80)))
                            SuspectTranscriptLog.append(rawUtterance, reason: "strip-emptied", context: "\(label) chunk \(i + 1) utt")  // TR-12
                            continue
                        }
                        if stripped != rawUtterance {
                            NSLog("[MetaWhisp] 🧹 %@ chunk %d utt: stripped hallucination (was %d → %d chars)", label, i + 1, rawUtterance.count, stripped.count)
                        }
                        let utteranceText = BrandGlossary.applyCorrections(stripped)
                        // TR-8: w.start/w.end are relative to the TRIMMED chunk;
                        // ITER-060.4: they are ALSO on the compressed (silence-
                        // cut) timeline — map back to raw chunk time first,
                        // then add the trimmed-lead offset.
                        let absStart = chunkStartSec + leadSec + cutResult.map.toOriginalSeconds(w.start)
                        let absEnd = chunkStartSec + leadSec + cutResult.map.toOriginalSeconds(w.end)
                        segments.append(StreamSegment(text: utteranceText, startSec: absStart, endSec: absEnd, speaker: speaker))
                    }
                }
            } catch {
                // AUD-002 — both retries failed; record the loss so it isn't hidden.
                failedChunks += 1
                if case TranscriptionError.planRefused(let words) = error { refused(words) }
                // No engine transcribed it: part of the meeting, booked as none.
                booking.add(seconds: Double(rawChunk.count) / 16000.0, viaProProxy: false)
                // ITER-073.3 — and keep the audio. Dictation has written a
                // Recovery WAV on failure for a long time; a meeting chunk just
                // evaporated, so the only copy of that stretch of the call was
                // gone the moment the second attempt failed. Save the raw chunk
                // (pre-trim, pre-cut) so nothing is destroyed by a bad minute of
                // network.
                let recovered = saveRecovery(rawChunk)
                NSLog("[MetaWhisp] ❌ Meeting %@ chunk %d failed (lost from transcript): %@ — audio recovery: %@",
                      label, i + 1, error.localizedDescription,
                      recovered?.path ?? "SAVE FAILED")
            }
        }
        return (segments, failedChunks, booking)
    }

    /// Decode a JSON `[String]` array stored on `Conversation`'s structured
    /// fields (participantsJSON / decisionsJSON / nextStepsJSON). Returns
    /// nil on parse failure, empty array passes through unchanged.
    /// Used by `fireMeetingRecap` to lift LLM-extracted lists into the
    /// recap popup payload.
    static func decodeStringArray(_ raw: String) -> [String]? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([String].self, from: data)
    }

    /// Split samples into chunks of ~`targetChunkSec` length, but cut at the
    /// QUIETEST 500ms window within ±`searchWindowSec` of the target boundary.
    /// Real speech rarely has 500ms of silence mid-word — this lands cuts on
    /// natural pauses and stops Whisper from losing words at boundaries.
    static func splitOnSilenceBoundaries(samples: [Float], targetChunkSec: Int, searchWindowSec: Int) -> [[Float]] {
        let sampleRate = 16000
        let target = targetChunkSec * sampleRate
        guard samples.count > target else { return [samples] }
        let searchHalf = searchWindowSec * sampleRate
        let windowSize = sampleRate / 2  // 500ms RMS window

        var out: [[Float]] = []
        var cursor = 0
        while cursor < samples.count {
            let remaining = samples.count - cursor
            if remaining <= target {
                out.append(Array(samples[cursor..<samples.count]))
                break
            }
            // Initial guess: target-cursor mark.
            let guess = cursor + target
            // Search range — clamp inside buffer.
            let searchStart = max(cursor + target / 2, guess - searchHalf)
            let searchEnd = min(samples.count - windowSize, guess + searchHalf)

            var bestIdx = guess
            var bestRMS: Float = .greatestFiniteMagnitude
            var i = searchStart
            // Step every 100ms (1600 samples) — cheap scan.
            let step = sampleRate / 10
            while i + windowSize <= searchEnd {
                let win = Array(samples[i..<i+windowSize])
                let rms = TranscriptionCoordinator.calculateRMS(win)
                if rms < bestRMS {
                    bestRMS = rms
                    bestIdx = i + windowSize / 2  // cut in middle of quietest window
                }
                i += step
            }
            out.append(Array(samples[cursor..<bestIdx]))
            cursor = bestIdx
        }
        return out
    }

    /// TASK-54 — a channel cut into turns, for an engine whose answer carries no phrase times: in the middle of every
    /// silence longer than 2 s (`MeetingAudioSilenceCutter`'s own definition) that has sound on both sides; a turn
    /// longer than `maxChunkSec` split as `splitOnSilenceBoundaries` splits a channel. Every sample stays, in order.
    static func splitAtLongSilences(samples: [Float], maxChunkSec: Int) -> [[Float]] {
        let frame = MeetingAudioSilenceCutter.frameSamples
        let cuts = MeetingAudioSilenceCutter.longSilentRuns(samples: samples)
            .filter { $0.lowerBound > 0 && $0.upperBound + frame <= samples.count }
            .map { ($0.lowerBound + $0.upperBound) / 2 }
        var pieces: [[Float]] = []
        var from = 0
        for end in cuts + [samples.count] where end > from {
            pieces += splitOnSilenceBoundaries(samples: Array(samples[from..<end]), targetChunkSec: maxChunkSec,
                                               searchWindowSec: 15)
            from = end
        }
        return pieces
    }

    /// Strip leading/trailing silence from a chunk. Defines silence as
    /// `RMS < 0.005` over a 100ms window. Keeps speech-only audio so Whisper
    /// has less material to hallucinate over.
    /// TR-8 (ITER-046 E): also reports how many samples were cut from the FRONT.
    /// Whisper's utterance timestamps are relative to the TRIMMED chunk, while
    /// `chunkStartSec` is the RAW chunk position — without the lead offset every
    /// utterance shifted earlier by the trimmed silence (tens of seconds in quiet
    /// chunks) and DualStreamMerger interleaved Me/Them wrongly.
    static func trimSilenceEdges(samples: [Float]) -> (samples: [Float], leadOffsetSamples: Int) {
        let sampleRate = 16000
        let win = sampleRate / 10  // 100ms
        let threshold: Float = 0.005
        guard samples.count > win * 2 else { return (samples, 0) }

        // Find first non-silent window.
        var start = 0
        while start + win <= samples.count {
            let rms = TranscriptionCoordinator.calculateRMS(Array(samples[start..<start+win]))
            if rms >= threshold { break }
            start += win
        }
        // Find last non-silent window.
        var end = samples.count - win
        while end > start {
            let rms = TranscriptionCoordinator.calculateRMS(Array(samples[end..<end+win]))
            if rms >= threshold { break }
            end -= win
        }
        let trimmedEnd = min(samples.count, end + win)
        guard trimmedEnd > start else { return (samples, 0) }
        return (Array(samples[start..<trimmedEnd]), start)
    }

    /// Reuse path: take the joined LiveAdvisor partials and append a single
    /// transcription of the tail (audio between the advisor's last successful
    /// tick and meeting stop). One engine call instead of N chunked calls.
    private func assembleMeetingTranscriptFromLive(
        liveText: String,
        tailMic: [Float],
        tailSys: [Float],
        engine: TranscriptionEngine
    ) async -> String {
        var fullText = liveText

        let tailMixed = MeetingRecorder.mix(mic: tailMic, system: tailSys)
        // Skip tail transcribe if it's tiny (≤ 1s) or below silence floor — same
        // RMS floor the chunked path uses, so silence behaves identically.
        guard tailMixed.count >= 16000 else {
            NSLog("[MetaWhisp] Meeting tail negligible (%d samples) — skip", tailMixed.count)
            return fullText
        }
        let rms = TranscriptionCoordinator.calculateRMS(tailMixed)
        guard rms >= 0.0005 else {
            NSLog("[MetaWhisp] Meeting tail silent (RMS=%.5f) — skip", rms)
            return fullText
        }

        do {
            let lang = AppSettings.shared.transcriptionLanguage == "auto" ? nil : AppSettings.shared.transcriptionLanguage
            // ITER-054 — this tail is part of the meeting (billed once by
            // wall-clock at finalize); never meter it on its own.
            let result = try await engine.transcribe(audioSamples: tailMixed, language: lang, promptWords: TranscriptionLanguageResolver.enginePromptWords(language: lang), countUsage: false)
            let rawText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            // Apply the same hallucination filter as the chunked path.
            // 2026-05-28: also strip mid-text artifacts so the tail can't
            // re-introduce DimaTorzok / «Продолжение следует» that the
            // chunked path now removes.
            if !rawText.isEmpty,
               !TranscriptionCoordinator.isAlwaysHallucination(rawText),
               !(rms < 0.003 && TranscriptionCoordinator.isHallucination(rawText)) {
                let stripped = TranscriptionCoordinator.stripHallucinationTokens(rawText)
                if stripped.isEmpty {
                    NSLog("[MetaWhisp] meeting tail emptied by strip (was %d chars)", rawText.count)
                } else {
                    if stripped != rawText {
                        NSLog("[MetaWhisp] 🧹 Meeting tail: stripped hallucination (was %d → %d chars)", rawText.count, stripped.count)
                    }
                    // Brand-name auto-correct (Brevo, etc.).
                    let text = BrandGlossary.applyCorrections(stripped)
                    if !fullText.isEmpty { fullText += "\n\n" }
                    fullText += text
                    NSLog("[MetaWhisp] Meeting tail transcribed (%.1fs, %d chars)", Double(tailMixed.count) / 16000.0, text.count)
                }
            } else {
                NSLog("[MetaWhisp] Meeting tail filtered (empty or hallucination)")
            }
        } catch {
            NSLog("[MetaWhisp] ❌ Meeting tail transcribe failed (keeping live partials): %@", error.localizedDescription)
        }
        return fullText
    }

    /// Persist the assembled transcript + downstream side effects (history,
    /// conversation grouping, recap notification, advice trigger). Identical
    /// for both the live-reuse and chunked-fallback paths.
    private func persistMeetingTranscript(fullText: String, duration: Double, elapsed: TimeInterval,
                                          recording: RecordingContext?) {
        let result = TranscriptionResult(
            text: fullText,
            language: AppSettings.shared.transcriptionLanguage,
            duration: duration,
            processingTime: elapsed,
            segments: []
        )
        guard let item = historyService.save(result) else {
            // The store refused it — a degraded (in-memory) session, or a save
            // that threw. Both return nil, and this used to fall through to a
            // "✅ Meeting transcribed" line (audit, P1). Write the transcript
            // where the user can get it, and say so.
            let stamp: String = {
                let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd-HH-mm-ss"
                return f.string(from: Date())
            }()
            var savedPath: String?
            if MeetingShutdown.planForUnsavedTranscript(chars: fullText.count) == .writeOut,
               let dir = TranscriptionCoordinator.recoveryDirectory() {
                let url = dir.appendingPathComponent(MeetingShutdown.transcriptFileName(stamp: stamp))
                do {
                    try fullText.write(to: url, atomically: true, encoding: .utf8)
                    savedPath = url.path
                } catch {
                    NSLog("[MetaWhisp] ❌ meeting transcript could not be written out either — %@",
                          error.localizedDescription)
                }
            }
            NSLog("[MetaWhisp] ❌ meeting transcript NOT stored (%d chars) — the library refused it; written out: %@",
                  fullText.count, savedPath == nil ? "no" : "yes")
            meetingRecorder.reportFinalization(
                error: savedPath == nil
                    ? "⚠️ The meeting could not be saved to your library, and the transcript could not be written out either"
                    : "⚠️ The meeting could not be saved to your library — the transcript is in \(savedPath!)",
                for: meetingRecorder.recordingGeneration)
            if fullText.count >= 20 {
                adviceService.triggerOnTranscription(text: fullText, source: "meeting")
            }
            return
        }
            item.source = "meeting"
            item.modelName = AppSettings.shared.selectedModel
            NSLog("[MetaWhisp] Meeting stored in Library: %d chars, %.0fs", fullText.count, duration)
            // Assign to Conversation (C1.1) — grouper creates a dedicated completed
            // conversation for the meeting and fires scheduleOnClose (structured gen +
            // memory + task extractors) automatically.
            // The recording's own snapshot (ITER-083): its event and real times
            // go onto the meeting, and its call name drives the grouper's
            // resume window, so a lid-bounce/wake-from-sleep doesn't fragment one
            // call into N rows.
            if recording == nil {
                NSLog("[MetaWhisp] ⚠️ meeting saved without its recording's snapshot — no event, times from its length")
            }
            conversationGrouper.assign(historyItem: item, recording: recording, meetingDurationSec: duration,
                                      inFlight: self.meetingRecordingsInFlight.filter { $0 != recording })
            NSLog("[MetaWhisp] meeting transcript saved: %d chars, %.0fs audio, conversation=%@", fullText.count, duration, item.conversationId?.uuidString ?? "(none)")

            // ITER-012 recap notification: fired by the meeting's processing
            // (`ConversationGrouper.scheduleOnClose` → `scheduleMeetingRecap`),
            // once, when the meeting is final — not per saved part (ITER-083).

        // AdviceService stays per-transcript (it's a real-time signal — user dictates,
        // advice surfaces immediately). Memory + Task extractors now run on conversation
        // close automatically via ConversationGrouper.scheduleOnClose — meetings close
        // on creation (single-shot), so extraction fires there too.
        if fullText.count >= 20 {
            adviceService.triggerOnTranscription(text: fullText, source: "meeting")
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // User may have changed permissions in System Settings — re-check everything
        PermissionsService.shared.refresh()
        coordinator?.refreshStatusLine()   // nil only in a second instance that is quitting

#if DEBUG
        startLayoutFixEventTapProbeIfRequested()
#endif
        // Settings may have changed while we were away; permission changes are
        // PermissionMonitor's (ITER-075 step 0, US-0.3).
        let layoutState = layoutSwitchController.start()
        NSLog("[LayoutFix] Re-armed on activation: %@ — accessibility=%@, enabled=%@, auto=%@, doubleShift=%@", layoutState.rawValue, AXIsProcessTrusted() ? "yes" : "no", AppSettings.shared.layoutFixEnabled ? "on" : "off", AppSettings.shared.layoutFixAutoEnabled ? "on" : "off", AppSettings.shared.layoutFixDoubleShiftEnabled ? "on" : "off")
    }

    /// Quitting used to drop a meeting in progress: the mic and system buffers
    /// live in RAM until `stop()` hands them on, so ⌘Q — or Sparkle's
    /// Install-and-Relaunch — took the whole recording with it (audit,
    /// 2026-09-06, P1). macOS is asked to wait while both channels are written
    /// to the Recovery folder, and the wait is bounded so a stuck write cannot
    /// turn a quit into a hang.
    /// Audio in hand that cannot be transcribed goes to the Recovery folder
    /// rather than out of scope. Returns the paths, if any were written, so
    /// the caller can tell the user where the meeting went (audit, P1).
    @discardableResult
    func rescueMeetingAudio(mic: [Float], system: [Float], reason: String) -> (mic: URL?, system: URL?) {
        guard case .rescue = MeetingShutdown.planForUntranscribable(micSamples: mic.count,
                                                                    systemSamples: system.count) else {
            NSLog("[MetaWhisp] %@ — nothing to rescue (%d mic, %d system samples)", reason, mic.count, system.count)
            return (nil, nil)
        }
        let stamp: String = {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd-HH-mm-ss"
            return f.string(from: Date())
        }()
        let names = MeetingShutdown.fileNames(stamp: stamp)
        let micURL = TranscriptionCoordinator.saveSamplesAsWav(mic, named: names.mic)
        let sysURL = TranscriptionCoordinator.saveSamplesAsWav(system, named: names.system)
        NSLog("[MetaWhisp] %@ — audio rescued: me %@, them %@", reason,
              micURL == nil ? "not written" : "written", sysURL == nil ? "not written" : "written")
        return (micURL, sysURL)
    }

    /// ITER-075 step 0, US-0.2 — `pkill`, which install scripts send, used to
    /// end the process at once and skip the meeting rescue below. A SIGTERM now
    /// goes through the normal quit, so a meeting in progress is written to the
    /// Recovery folder first.
    ///
    /// The quit starts from a run-loop timer, not from the signal's own
    /// main-queue block. During a meeting `terminate:` waits in a nested run
    /// loop for replies that are themselves main-queue blocks, and a run loop
    /// nested inside a main-queue block never runs them, so the app would hang.
    /// A repeat SIGTERM while quitting is ignored.
    private func handleSIGTERMAsQuit() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, !self.quitRequested else { return }
            self.quitRequested = true
            NSLog("[MetaWhisp] SIGTERM — quitting through the normal path, meeting rescue included")
            NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
        }
        source.resume()
        sigtermSource = source
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // ITER-076 B1 — a quit is Stop for the agent's errands, at once: records saved, the Mac and the lease free.
        let runsReturned = AgentService.shared.appWillQuit()
        // ITER-076 stage 9d (№ 20) — one answer, once what the quit waits for has ended: the stopped runs' tabs
        // closed, within Stop's limit, and the meeting rescued, within its deadline.
        let reply = QuitReply { NSApp.reply(toApplicationShouldTerminate: true) }
        if let runsReturned {
            let closed = reply.wait(within: AgentRun.stopLimit)
            Task {
                await runsReturned.value
                closed()
            }
        }
        let plan = MeetingShutdown.plan(
            isRecording: meetingRecorder.isRecording,
            isStarting: meetingRecorder.isStarting,
            micSamples: meetingMic.currentSampleCount,
            systemSamples: systemAudioCapture.currentSampleCount)
        guard case let .rescue(micCount, sysCount) = plan else {
            NSLog("[MetaWhisp] quit — no meeting to rescue")
            return reply.answer
        }
        NSLog("[MetaWhisp] quit during a meeting — rescuing %d mic + %d system samples to the Recovery folder",
              micCount, sysCount)
        // Busy while the WAVs are written; the process ends right after.
        leaseTracker.meetingTranscriptionStarted()
        let capture = meetingRecorder.stop()
        let stamp: String = {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd-HH-mm-ss"
            return f.string(from: Date())
        }()
        let names = MeetingShutdown.fileNames(stamp: stamp)
        // The wait ends either way: a write that hangs must not hold the quit.
        let rescued = reply.wait(within: .seconds(MeetingShutdown.rescueDeadlineSeconds))
        DispatchQueue.global(qos: .userInitiated).async {
            let mic = TranscriptionCoordinator.saveSamplesAsWav(capture.mic, named: names.mic)
            let sys = TranscriptionCoordinator.saveSamplesAsWav(capture.system, named: names.system)
            NSLog("[MetaWhisp] quit rescue done — me: %@, them: %@",
                  mic == nil ? "not written" : "written", sys == nil ? "not written" : "written")
            DispatchQueue.main.async { MainActor.assumeIsolated { rescued() } }
        }
        return reply.answer
    }

    /// FEAT-0006 — opens `Tracker.store`, makes `TrackerService.shared`, starts the socket. A store that cannot open
    /// leaves the socket answering with that reason, never silence.
    @discardableResult
    private func startTracker() -> ModelContainer? {
        var container: ModelContainer?
        do {
            container = try TrackerStore.makeContainer(url: TrackerStore.fileURL)
        } catch {
            NSLog("[Tracker] Tracker.store could not be opened: %@", error.localizedDescription)
        }
        if let container {
            let service = TrackerService(main: historyService.modelContainer, tracker: container)
            TrackerService.shared = service
            // FEAT-0006 §9b P7 — once: the "waiting on" tasks of before go to Archive (restorable there).
            do {
                try WaitingOnCleanup.runOnce(service: service)
            } catch {
                NSLog("[Tracker] waiting-on cleanup not done, next launch tries again: %@", error.localizedDescription)
            }
        }
        // Runs on the main queue (the server's default), so it is on the main actor.
        let server = TrackerSocketServer(path: TrackerSocketServer.defaultPath) { request in
            MainActor.assumeIsolated {
                TrackerService.shared?.handle(request)
                    ?? .failure(TrackerFailure(.internalError, "MetaWhisp's task store could not be opened."))
            }
        }
        do {
            try server.start()
            trackerSocket = server
        } catch {
            NSLog("[Tracker] socket not started: %@", "\(error)")
        }
        return container
    }

    func applicationWillTerminate(_ notification: Notification) {
        // FEAT-0006 — the socket file goes with the app, so the tool sees "not running" and starts it again.
        trackerSocket?.stop()
        layoutSwitchController.stop()
        leaseTracker.quitting()
#if DEBUG
        layoutFixEventTapProbe?.stop()
#endif
        NSLog("[MetaWhisp] Terminating")
    }

#if DEBUG
    private func startLayoutFixEventTapProbeIfRequested() {
        guard CommandLine.arguments.contains("--layout-fix-event-tap-probe") else { return }

        let probe = layoutFixEventTapProbe ?? GlobalInputEventTapProbe()
        let state = probe.start()
        layoutFixEventTapProbe = probe
        NSLog("[LayoutFixProbe] State: %@", state.rawValue)
    }
#endif

    /// Draw MW waveform logo programmatically for menu bar (template image).
    private static func createMWMenuBarIcon() -> NSImage {
        let w: CGFloat = 20
        let h: CGFloat = 14
        let img = NSImage(size: NSSize(width: w, height: h), flipped: true) { rect in
            let path = NSBezierPath()
            path.lineWidth = 1.8
            path.lineCapStyle = .round
            path.lineJoinStyle = .round

            // MW waveform shape — matches the logo
            // M: up-down-up  W: down-up-down
            let pts: [(CGFloat, CGFloat)] = [
                (1, 10),     // start bottom-left
                (3, 3),      // M peak 1
                (5.5, 8),    // M valley
                (8, 3),      // M peak 2 / center
                (10.5, 10),  // W valley 1
                (13, 4),     // W peak
                (15.5, 10),  // W valley 2
                (18, 3),     // end top-right
            ]

            path.move(to: NSPoint(x: pts[0].0, y: pts[0].1))
            // Use curve through points for smooth waveform
            for i in 1..<pts.count {
                let prev = pts[i - 1]
                let curr = pts[i]
                let cx1 = prev.0 + (curr.0 - prev.0) * 0.5
                let cx2 = prev.0 + (curr.0 - prev.0) * 0.5
                path.curve(to: NSPoint(x: curr.0, y: curr.1),
                           controlPoint1: NSPoint(x: cx1, y: prev.1),
                           controlPoint2: NSPoint(x: cx2, y: curr.1))
            }

            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        img.isTemplate = true
        return img
    }

    // MARK: - ITER-026 v2 — dictation-during-meeting hooks

    /// Called by `TranscriptionCoordinator` whenever a top-level dictation /
    /// voice question / translate hotkey starts. If a meeting recording is
    /// active, pause its mic stream so the user's spoken words don't leak
    /// into the meeting transcript, AND show a card with an "End meeting"
    /// button so the user can finalize the recording right there.
    func dictationDidStart() {
        guard meetingRecorder.isRecording else { return }
        meetingRecorder.pauseMic()
        let endNote = MWNotification(
            kind: .recordingStopped,
            title: "Meeting recording in progress",
            body: "Tap to end meeting now (otherwise it continues after dictation)",
            onTap: { [weak self] in
                guard let self else { return }
                NSLog("[CallDetect] User tapped 'End meeting' from dictation card")
                self.stopMeetingRecording(reason: "dictation-end-card-tap")
            }
        )
        MWNotificationStack.shared.push(endNote)
    }

    /// Called when the dictation/voice/translate hotkey path finishes
    /// (transcription completed OR cancelled OR error). Resumes mic capture
    /// for the still-running meeting if any.
    func dictationDidEnd() {
        guard meetingRecorder.isRecording else { return }
        meetingRecorder.resumeMic()
    }

    // MARK: - ITER-026 v2 — meeting auto-start gate

    /// 1-sec polling loop. Samples frontmost window state + fullscreen +
    /// audio activity, feeds `MeetingAutoStartGate.evaluate(...)`, and on
    /// `.fallbackReady` runs the countdown + audio-sniff sequence.
    /// Skips entirely while a recording is already running or while a
    /// countdown is mid-flight — those states own the audio pipeline.
    private func startMeetingAutoStartTickLoop() {
        meetingAutoStartTickTask?.cancel()
        meetingAutoStartTickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }

                // TASK-37 — what this look is for: the auto-start gate, and the "a call started" card while the
                // screen monitor, the card's other source, is not running. Same check whether we're recording
                // or not; with meetings or Auto-detect calls off nothing is looked at.
                let watch = CallWatch.plan(
                    meetingsOn: AppSettings.shared.meetingsOn,
                    autoDetect: AppSettings.shared.autoDetectCalls,
                    autoStart: AppSettings.shared.callsAutoStartEnabled,
                    screenMonitorRuns: self.screenContext.isActive)
                if !watch.asksGate { MeetingAutoStartGate.shared.reset() }
                guard watch.looks else { continue }
                // TASK-46 — the call apps' audio, whatever is in front and through
                // a countdown: a call left is told by its app letting go, not by
                // its window.
                self.callWatch.hear(CallMicHolders.read(), at: Date())

                // Skip while a countdown is in flight — gate is mid-decision.
                if self.meetingCountdownInFlight {
                    continue
                }

                // Sample frontmost window state — needed for both gate
                // evaluation and following the recording's call.
                guard let frontApp = NSWorkspace.shared.frontmostApplication else {
                    MeetingAutoStartGate.shared.reset()
                    continue
                }
                let bundleID = frontApp.bundleIdentifier ?? ""
                let appName = frontApp.localizedName ?? ""
                // The card's look keeps the Screen Context list, as the screen monitor's does: an app the list
                // excludes is not read for the card. Auto-start's look does not ask the list, as before.
                let list = self.screenContext.currentPolicy()
                let excluded = !ScreenContextPolicy.isCaptureAllowed(
                    appName: appName, bundleID: bundleID, blacklist: list.blacklist, whitelist: list.whitelist)
                guard watch.reads(excludedApp: excluded) else { continue }
                let title = self.frontmostWindowTitle(pid: frontApp.processIdentifier) ?? ""
                // TASK-28 — the front tab's address names a call that a browser's title hides.
                let page = await BrowserTabAddress.read(pid: frontApp.processIdentifier, bundleID: bundleID)
                let callName = SystemAudioCaptureService.detectCallContext(
                    bundleID: bundleID, appName: appName, windowTitle: title, pageURL: page.url
                )
                // What the card was told is the detector's one record, the screen monitor's too: whichever of the
                // two looks next tells a change, so a call announced by one is ended by the other (Codex, P2).
                // A page that could not be read is not "the call ended": nothing changes this time.
                if watch.tellsCard(excludedApp: excluded),
                   callName != nil || page != .unknown,
                   self.screenContext.noteCallDetection(callName) {
                    NSLog("[CallDetect] front window: call-context change: %@ (app=%@), the screen monitor is not running",
                          callName ?? "nil", appName)
                    self.handleCallContext(callName)
                }
                guard watch.asksGate else { continue }
                // TASK-46 — the call in front as a recording's call is told: its
                // room, in the call app that plays it. A page that could not be read
                // tells nothing. A browser's call page with no room (Teams on the
                // web) is told as such: no room decides for it, but the hold on a
                // call stopped by hand counts it as another call in front.
                let frontRoom = CallIdentity.room(bundleID: bundleID, pageURL: page.url, windowTitle: title)
                let frontCallApp = CallMicHolders.appKey(bundleID)
                let front: CallChangeTracker.Front = page == .unknown ? .unknown
                    : frontRoom.map { .room($0, app: frontCallApp ?? bundleID.lowercased()) }
                    ?? (callName != nil && BrowserIdentity.isBrowser(bundleID)
                        ? .callWithoutRoom(app: frontCallApp ?? bundleID.lowercased()) : .noRoom)

                // Calendar STRONG signal: any non-allday event that has just
                // started (within last 65s, not yet ended). Lets the gate
                // bypass the 10-sec sustained fallback when calendar says
                // "you have a meeting now". User explicit spec 2026-05-02:
                // "Если митинг начинается в два, то ровно в два часа
                // начинается запись".
                // ITER-075 step 1 (1.1) — the occurrences themselves are kept:
                // the start arms its end check with the occurrence's own end.
                let startingOccurrence = self.calendarReader.occurrenceStartingNow()
                // …and the same event while it is STILL running, so an
                // attempt that captured nothing can be made again (the gate
                // bounds how often, see CalendarAutoStartRetry).
                let runningOccurrence = self.calendarReader.occurrenceInProgress()
                // ITER-083 — the gate is told occurrences, not series: every day
                // of a daily shares one series id.
                let calendarEvent = startingOccurrence.map(\.gateEvent)
                let calendarRunning = runningOccurrence.map(\.gateEvent)
                // The gate only answers with an id from this tick's occurrences;
                // a miss would start a recording with no calendar end check, so
                // it is logged loudly.
                func occurrence(_ eventID: String) -> CalendarOccurrence? {
                    let found = [startingOccurrence, runningOccurrence].compactMap { $0 }.first { $0.key == eventID }
                    if found == nil {
                        NSLog("[CallDetect] ❌ the gate chose eventID=%@, which is not among this tick's occurrences — the recording has no calendar end check",
                              eventID)
                    }
                    return found
                }

                // TASK-46 — a call stopped by hand is followed while nothing records:
                // a move to another call ends its hold, as during a recording.
                if !self.meetingRecorder.isRecording { self.callWatch.followHeld(front: front, at: Date()) }

                // TASK-46 (owner D3) — the running event's retry needs the person in
                // its own call: its room when it has one (a call app's own call for a
                // link it hosts), joined (its call plays), not the tab of the
                // recording that just ended, nor the call stopped by hand while the
                // person stays in it.
                let eventCallInFront = runningOccurrence.map {
                    CalendarAutoStartRetry.inEventsCall(callInFront: callName != nil,
                                                        frontCall: self.callWatch.frontCall(room: frontRoom,
                                                                                            app: frontCallApp),
                                                        eventRooms: $0.callRooms, endedCall: self.callWatch.lastCall,
                                                        endedCallHeld: self.callWatch.lastCallHeld,
                                                        joined: self.callWatch.joined(frontCallApp))
                }

                let decision = MeetingAutoStartGate.shared.evaluate(
                    callName: callName,
                    callApp: callName == nil ? nil : bundleID,
                    calendarEventNow: calendarEvent,
                    calendarEventInProgress: calendarRunning,
                    isRecording: self.meetingRecorder.isRecording || self.meetingRecorder.isStarting,
                    practiceHoldsCapture: self.captureArbiter.refusal != nil,
                    // TASK-28 — a page that could not be read is not "no call in front".
                    callObserved: callName != nil || page != .unknown,
                    eventCallInFront: eventCallInFront
                )

                // TASK-46 — a recording runs until its call ends; the calendar moves
                // nothing (owner D1, 2026-12-08). The person moving to another call
                // ends this recording and starts that call's. A recording started by
                // hand has no call watched: the person ends it.
                if self.meetingRecorder.isRecording {
                    if let call = self.callWatch.observe(front: front,
                                                         generation: self.meetingRecorder.recordingGeneration,
                                                         at: Date()) {
                        await self.moveRecording(to: call, frontCallName: callName, frontApp: frontCallApp,
                                                 windowTitle: title)
                    }
                    continue
                }
                if self.meetingRecorder.isStarting {
                    continue
                }

                // Not recording → handle the countdown decisions normally.
                switch decision {
                case .idle, .tracking:
                    continue
                case let .fallbackReady(name):
                    // TASK-46 (owner D4) — named by the meeting the screen matches: its
                    // room's link, the title its window shows, else the meeting running
                    // now; an early join is named from the start.
                    let occurrence = CallMeetingMatch.pick(
                        room: frontRoom, windowTitle: title,
                        candidates: self.calendarReader.occurrencesForCall()
                            .filter { !MeetingAutoStartGate.shared.isDeclined(eventID: $0.key) },
                        now: Date(), excluding: nil)
                    NSLog("[CallDetect] gate fallback ready for %@ (meeting matched: %@) — running countdown",
                          name, occurrence?.key ?? "none")
                    await self.runCountdownAndStartRecording(name: occurrence?.title ?? name, source: "fallback",
                                                             occurrence: occurrence)
                case let .calendarReady(name, eventID):
                    NSLog("[CallDetect] gate calendar ready for %@ (eventID=%@) — running countdown", name, eventID)
                    await self.runCountdownAndStartRecording(name: name, source: "calendar",
                                                             occurrence: occurrence(eventID))
                }
            }
        }
    }

    /// TASK-46 — the person moved from the recording's call to another
    /// (`RecordingCallWatch`). The recording of the call left ends as a
    /// transition (`StopOutcome.transition`), and the new call starts as its own
    /// recording — only as a call in front would (held, spent and turned-off
    /// calls start nothing, review S2 #12) — named by the meeting the screen
    /// matches (owner D4) and watched as that call from its first second.
    private func moveRecording(to call: (id: String, app: String), frontCallName: String?, frontApp: String?,
                               windowTitle: String) async {
        let gate = MeetingAutoStartGate.shared
        let name = RecordingCallWatch.name(of: call, frontCallName: frontCallName, frontApp: frontApp)
        let mayStart = gate.mayStartChangedCall(name, inFront: frontApp == call.app)
        let left = currentRecording?.occurrenceKey
        NSLog("[CallDetect] the call moved (to a %@ call in %@) — the recording ends; the new call %@",
              RecordingCallWatch.room(of: call) == nil ? "call app's" : "room's", call.app,
              mayStart ? "starts" : "is held or spent, nothing starts")
        stopMeetingRecording(reason: "call-changed:\(call.app)")
        guard mayStart else { return }
        let occurrence = CallMeetingMatch.pick(
            room: RecordingCallWatch.room(of: call), windowTitle: frontApp == call.app ? windowTitle : nil,
            candidates: calendarReader.occurrencesForCall().filter { !gate.isDeclined(eventID: $0.key) },
            now: Date(), excluding: left)
        await runCountdownAndStartRecording(name: occurrence?.title ?? name ?? "Call", source: "call-change",
                                            occurrence: occurrence, seed: call)
    }

    /// Window-title for the given pid via Accessibility API. Mirror of the
    /// helper inside `ScreenContextService.getActiveWindowTitle` so the gate
    /// loop doesn't depend on the screen-context tick (30s) for fresh data.
    private func frontmostWindowTitle(pid: pid_t) -> String? {
        let appRef = AXUIElementCreateApplication(pid)
        var focusedWindow: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(appRef, kAXFocusedWindowAttribute as CFString, &focusedWindow)
        guard result == .success, let window = focusedWindow else { return nil }
        // swiftlint:disable:next force_cast — AX API is dynamic, but this
        // pattern is well-established across the codebase.
        let axWindow = window as! AXUIElement
        var titleValue: CFTypeRef?
        let titleResult = AXUIElementCopyAttributeValue(axWindow, kAXTitleAttribute as CFString, &titleValue)
        guard titleResult == .success else { return nil }
        return titleValue as? String
    }

    /// Show the 5-sec countdown plashka, then start `meetingRecorder`. Three
    /// seconds into the recording, sample `audioLevel` — if silent, stop and
    /// don't persist (AFK / room actually empty). Otherwise normal flow.
    private func runCountdownAndStartRecording(name: String, source: String,
                                               occurrence: CalendarOccurrence?,
                                               seed: (id: String, app: String)? = nil) async {
        // One source for the event: the id the recording is tagged with is the
        // occurrence's, so the end check can never disagree with it.
        let calendarEventID = occurrence?.key
        meetingCountdownInFlight = true
        defer { meetingCountdownInFlight = false }

        // 5-sec countdown with cancellable plashka.
        let countdownNote = MWNotification(
            kind: .call,
            title: "\(name) — recording in 5s",
            body: "Tap × on this card to cancel",
            onTap: nil
        )
        let cancelToken = countdownNote.id
        MWNotificationStack.shared.push(countdownNote)
        for _ in 0..<5 {
            try? await Task.sleep(for: .seconds(1))
            // TASK-26 — the plan or the last own key may go meanwhile: nothing starts, and it is no refusal of the user's.
            guard AppSettings.shared.meetingsOn else {
                MWNotificationStack.shared.dismiss(id: cancelToken)
                if let calendarEventID { MeetingAutoStartGate.shared.refund(eventID: calendarEventID) }
                return
            }
            // If user dismissed by clicking ×, the card is no longer in the stack.
            let stillVisible = MWNotificationStack.shared.items.contains { $0.id == cancelToken }
            guard stillVisible else {
                NSLog("[CallDetect] %@ countdown cancelled by user", name)
                // Dismissing the countdown is a refusal too — the event must
                // not come back on its own a minute later.
                if let calendarEventID { MeetingAutoStartGate.shared.decline(eventID: calendarEventID) }
                MeetingAutoStartGate.shared.stoppedByHand()
                return
            }
        }
        MWNotificationStack.shared.dismiss(id: cancelToken)

        guard AppSettings.shared.meetingsOn else { return }
        // Re-check: user may have manually started/stopped during countdown.
        guard !meetingRecorder.isRecording, !meetingRecorder.isStarting, !recorder.isRecording else {
            NSLog("[CallDetect] %@ countdown end — but already recording, skip auto-start", name)
            return
        }
        // Start recording. ITER-026 v2 — gate-triggered = NOT manual; full
        // silence + maxDuration guards apply.
        // Taken before the recorder starts: the end check's 10-minute floor
        // counts from here, from its very first arm.
        let sessionStart = Date()
        // Refused when the practice took the microphone during the
        // countdown; the refusal is on the meeting's line. Nothing below is
        // set for a meeting that is not starting. (The recorder's capture
        // runs in a task that gets the main actor only at this function's
        // next await, after these lines; the lease, the one synchronous
        // observer of its start, reads none of them.)
        guard meetingRecorder.start(manualMode: false) else {
            NSLog("[CallDetect] %@ countdown end — the practice has the microphone, skip auto-start", name)
            // Not an attempt: the same event may start once the practice ends
            // (step-1 review #6).
            if let calendarEventID { MeetingAutoStartGate.shared.refund(eventID: calendarEventID) }
            return
        }
        NSLog("[CallDetect] ▶️ %@ auto-start (%@, eventID=%@)", name, source, calendarEventID ?? "(nil)")
        // TASK-46 — this recording's call is watched from now: the call it was
        // moved to, else the first call seen.
        callWatch.began(generation: meetingRecorder.recordingGeneration, seed: seed, at: sessionStart)
        didAutoStartRecording = true
        // ITER-083 — what this recording is, fixed now. A calendar start has
        // its occurrence, and so has a start the screen matched to a meeting
        // (TASK-46 D4); any other start has only the call's name.
        currentRecording = occurrence.map { RecordingContext.calendar($0, startedAt: sessionStart) }
            ?? RecordingContext.fallback(callName: name, startedAt: sessionStart)
        calendarEndNotifyAttempts = 0
        calendarEndOverrunCardShown = false

        // ITER-034 — schedule the calendar-end auto-stop. Fires at the
        // occurrence's own end + grace (ITER-075 step 1, 1.1) and decides via
        // `CalendarEndStopDecision.evaluate(...)`. Skipped for:
        //   • fallback path (no occurrence)
        //   • all-day events (heuristic: > 6h duration treated as all-day)
        if let occurrence {
            let durationSec = occurrence.end.timeIntervalSince(occurrence.start)
            if durationSec <= 6 * 3600 {
                self.armCalendarEndStopTask(eventID: occurrence.key, eventEnd: occurrence.end,
                                            sessionStart: sessionStart)
            } else {
                NSLog("[CalendarEndStop] skip arming (title %d chars, duration %.0fs > 6h, treated as all-day)",
                      name.count, durationSec)
            }
        }

        // 3-sec post-start audio sniff. If meeting room is empty (AFK / no
        // one talking) we stop without saving so the user doesn't get a
        // "Quick note (empty)" Conversation row clogging Library.
        // ITER-060 units fix: compare RAW rms (boosted 0.01 = raw 8e-6, so the
        // old 3-second check could never fire). Codex review 2026-08-07: a
        // single 3s sample would discard a REAL meeting whose first seconds are
        // join-silence (everyone muted, reading a slide). Observe the first 60s
        // instead: any audible moment (raw ≥ 0.004 ≈ empty-room ambient
        // ceiling) keeps the recording; discard only if the whole minute was
        // dead quiet.
        // Bound to THIS recording: a sniff that outlived its meeting used to
        // judge — and could discard — the manual meeting started in its place.
        // And it reads a latched PEAK, not the latest buffer: sampling one
        // buffer every five seconds could miss every audible moment between
        // polls and discard a real meeting (review round twelve).
        let sniffGeneration = meetingRecorder.recordingGeneration
        guard !meetingRecorder.isManualMode else { return }
        meetingRecorder.markSniffStart()
        // TASK-46 — the minute runs as a task of its own: the loop that started
        // this recording goes back to watching its call at once, so a move to
        // another call in that minute is seen (review S2-R2 #9).
        Task { @MainActor [weak self] in
            await self?.sniffFirstMinute(name: name, generation: sniffGeneration)
        }
    }

    /// The first minute's audio sniff of a recording the app started (see
    /// above): discards the recording when the whole minute was dead quiet.
    private func sniffFirstMinute(name: String, generation sniffGeneration: Int) async {
        var sniffHeardAudio = false
        for _ in 0 ..< 12 {
            try? await Task.sleep(for: .seconds(5))
            guard meetingRecorder.isRecording,
                  meetingRecorder.recordingGeneration == sniffGeneration else { return }
            if meetingRecorder.sniffPeakRMS >= 0.004 {
                sniffHeardAudio = true
                break
            }
        }
        guard meetingRecorder.recordingGeneration == sniffGeneration, !meetingRecorder.isManualMode else { return }
        NSLog("[CallDetect] post-start sniff verdict: %@ (peak rawRMS=%.4f over the first 60s, still recording: %@)", sniffHeardAudio ? "audio heard — keeping" : "silent", meetingRecorder.sniffPeakRMS, meetingRecorder.isRecording ? "yes" : "no")
        if meetingRecorder.isRecording, !sniffHeardAudio, meetingRecorder.micHasPermission,
           meetingRecorder.micProducedThisRecording,
           meetingRecorder.micHadOutage || meetingRecorder.micIsDownNow {
            // RMS says nothing when the mic was, or is, being recovered: the
            // user may have been talking the whole time. Keep the recording —
            // discarding it here would lose the meeting silently. A mic that
            // simply has no permission is not an outage and gets no such
            // pass (review, 2026-09-03).
            NSLog("[CallDetect] %@ post-start sniff inconclusive — mic had an outage, keeping the recording", name)
        } else if meetingRecorder.isRecording, !sniffHeardAudio {
            NSLog("[CallDetect] ⚠️ %@ post-start sniff — 60s of silence (rawRMS=%.4f), stopping discardly",
                  name, meetingRecorder.rawRMSLevel)
            // Stop recorder — its onAutoStop won't fire (this isn't an auto-stop reason),
            // we just stop and don't persist anything. If the stop itself
            // finds the mic had been down, the discard is still said out loud.
            let discarded = meetingRecorder.stop()
            reportMicOutageIfAny(discarded, discarded: true)
            // ITER-083 — the window starts it again, but not forever.
            MeetingAutoStartGate.shared.startCapturedNothing()
            didAutoStartRecording = false
            currentRecording = nil
            calendarHardStopTask?.cancel()
            calendarHardStopTask = nil
        }
    }

    /// ITER-034 — schedule calendar-end auto-stop. Re-schedules itself on
    /// `notifyAndExtend` / `silentExtend` outcomes. Cancelled by `stopMeetingRecording`.
    private func armCalendarEndStopTask(eventID: String, eventEnd: Date, sessionStart: Date) {
        calendarHardStopTask?.cancel()
        let attemptsAtSchedule = calendarEndNotifyAttempts
        let now = Date()
        // Fire at endDate + grace, OR right now if already past (e.g. re-arm
        // after a notifyAndExtend whose deadline already lapsed), and never in
        // the first 10 minutes of the session (ITER-035-followup). ITER-075
        // step 1 (1.1): the floor counts from the session's start, taken before
        // the recorder started. The recorder's own start time is set later,
        // inside its start task, so the old floor never applied to the first
        // check and a past end fired a «still recording» card within seconds.
        let fireAt = CalendarEndStopSchedule.fireAt(eventEnd: eventEnd, sessionStart: sessionStart, now: now)
        let delay = fireAt.timeIntervalSince(now)
        NSLog("[CalendarEndStop] armed for eventID=%@ end=%@ fireIn=%.0fs (attempt=%d)",
              eventID, "\(eventEnd)", delay, attemptsAtSchedule)
        calendarHardStopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            // If recording stopped/changed underneath us, bail.
            guard self.meetingRecorder.isRecording,
                  self.currentRecording?.occurrenceKey == eventID else {
                NSLog("[CalendarEndStop] fire — but state moved on, skip")
                return
            }
            // ITER-034.1 (2026-05-11) — sliding-window guards. Instantaneous
            // `audioLevel` was the original input but it dropped below the
            // quiet threshold during the natural 200-500ms pauses between
            // sentences → bug report «созвон закончился по календарю в
            // середине обсуждения». We now feed the decider three signals:
            //   • `rms` — instantaneous (kept for the fast-path quiet check
            //     when EVERYTHING else also says "over")
            //   • `recentAudioActive` — true iff `audioLevel` was NOT
            //     continuously below threshold for the last 30s (sliding
            //     window via MeetingRecorder's silence guard)
            //   • `lastCallSeenAt` — when the call detector last saw a call
            //     in front (Zoom / Meet / Teams / FaceTime / etc); the
            //     decider counts a sighting within five minutes. User-
            //     requested signal: if the call is still on screen, keep
            //     recording. 2026-10-20: read from the detector itself, not
            //     from a second probe over stored captures.
            // Either sliding-window signal vetoes stopNow; the decider falls
            // back to notifyAndExtend which surfaces the overrun card.
            // ITER-060 units fix: the decider's quietRMSThreshold (0.005) is a
            // RAW-rms calibration — feed it raw, not the boosted UI level.
            let rms = self.meetingRecorder.rawRMSLevel
            let recentAudioActive = !self.meetingRecorder.hasBeenContinuouslyQuiet(forAtLeast: 30)
            let fireTime = Date()
            let lastCallSeenAt = self.screenContext.lastCallSeenAt
            let decision = CalendarEndStopDecision.evaluate(
                now: fireTime,
                eventEnd: eventEnd,
                audioRMSLastNSec: rms,
                notifyAttemptsSoFar: self.calendarEndNotifyAttempts,
                recentAudioActive: recentAudioActive,
                lastCallSeenAt: lastCallSeenAt,
                overrunCardShown: self.calendarEndOverrunCardShown,
                quietForSeconds: self.meetingRecorder.quietFor,
                // TASK-46 (owner D1) — a call still on is never stopped here.
                recordingCall: self.callWatch.callState(generation: self.meetingRecorder.recordingGeneration)
            )
            NSLog("[CalendarEndStop] fire eventID=%@ rms=%.4f recentAudio=%@ callSeen=%@ attempts=%d cardShown=%@ decision=%@",
                  eventID, rms,
                  recentAudioActive ? "YES" : "NO",
                  lastCallSeenAt.map { String(format: "%.0fs ago", fireTime.timeIntervalSince($0)) } ?? "never",
                  self.calendarEndNotifyAttempts,
                  self.calendarEndOverrunCardShown ? "YES" : "NO", "\(decision)")
            switch decision {
            case .keepRunning:
                // Should not normally happen at fire time (we slept past
                // grace). Re-arm in 60s as safety.
                self.armCalendarEndStopTask(eventID: eventID, eventEnd: eventEnd, sessionStart: sessionStart)
            case .stopNow:
                self.stopMeetingRecording(reason: "calendar-end-grace:\(eventID)")
            case let .silentExtend(newDeadline):
                // Both audio + a seen call say ongoing → extend without bothering
                // the user. No card, no notify-attempt counter bump. We only
                // re-arm the next check at `newDeadline`.
                let pseudoEnd = newDeadline.addingTimeInterval(-CalendarEndStopDecisionRules.defaultGraceSeconds)
                self.armCalendarEndStopTask(eventID: eventID, eventEnd: pseudoEnd, sessionStart: sessionStart)
            case let .notifyAndExtend(newDeadline):
                self.calendarEndNotifyAttempts += 1
                // ITER-035-followup (2026-05-12) — use the new `recordingOverrun`
                // kind so the title reads «STILL RECORDING» (truthful) instead
                // of the old «RECORDING STOPPED» (misleading — the recorder is
                // CONTINUING here, not stopping).
                let card = MWNotification(
                    kind: .recordingOverrun,
                    title: "Calendar slot ended — still recording",
                    body: "Audio activity detected, keeping the recording going. Tap to stop now, or it will re-check in 5 min.",
                    onTap: { [weak self] in
                        guard let self else { return }
                        self.stopMeetingRecording(reason: "calendar-end-overrun-card-tap:\(eventID)")
                    }
                )
                self.calendarEndOverrunCardShown = true
                MWNotificationStack.shared.push(card)
                // Re-arm: pretend the new deadline is the eventEnd-anchor +
                // grace, so we sleep until newDeadline before re-evaluating.
                let pseudoEnd = newDeadline.addingTimeInterval(-CalendarEndStopDecisionRules.defaultGraceSeconds)
                self.armCalendarEndStopTask(eventID: eventID, eventEnd: pseudoEnd, sessionStart: sessionStart)
            case let .extendWithoutCard(newDeadline):
                // Uncertain, but nothing to ask (card already shown, a call
                // seen, or the room quiet): count the round toward the hard
                // stop and re-check, no card.
                self.calendarEndNotifyAttempts += 1
                let pseudoEnd = newDeadline.addingTimeInterval(-CalendarEndStopDecisionRules.defaultGraceSeconds)
                self.armCalendarEndStopTask(eventID: eventID, eventEnd: pseudoEnd, sessionStart: sessionStart)
            case .hardStop:
                self.stopMeetingRecording(reason: "calendar-end-hard-stop:\(eventID)")
            }
        }
    }

    // MARK: - ITER-034.2 Recovery dir cleanup (2026-05-11)

    /// Delete `.wav` files in `~/Library/Application Support/MetaWhisp/Recovery/`
    /// older than 7 days. Idempotent: zero-op when nothing's old, deletes
    /// whatever crossed the cutoff otherwise. No flag-gating — this is a
    /// recurring janitor pass, not a one-time migration.
    ///
    /// Why 7 days: Recovery serves resurrected-after-crash transcription;
    /// a wav still around after a week was never going to be picked up
    /// (the user has moved on, the conversation isn't going to be salvaged).
    /// Earlier audit (2026-05-11) surfaced 13 .wav files from May 7-8 totaling
    /// 12 MB — accumulated over a year because the original code path that
    /// wrote them never had a paired delete on success.
    ///
    /// Failure mode is silent — we log warnings but never throw or block
    /// app startup. A dir-doesn't-exist case is fine; an unreadable file is
    /// logged and skipped.
    private func cleanupStaleRecoveryWavs() {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return
        }
        let recoveryDir = AppIdentity.current.supportDirectory(applicationSupport: appSupport)
            .appendingPathComponent("Recovery", isDirectory: true)
        guard fm.fileExists(atPath: recoveryDir.path) else { return }

        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        let resourceKeys: [URLResourceKey] = [.contentModificationDateKey, .nameKey]

        guard let enumerator = fm.enumerator(
            at: recoveryDir,
            includingPropertiesForKeys: resourceKeys,
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return }

        var deleted = 0
        var totalBytes: Int64 = 0
        for case let url as URL in enumerator {
            guard url.pathExtension.lowercased() == "wav" else { continue }
            guard let vals = try? url.resourceValues(forKeys: Set(resourceKeys)),
                  let mtime = vals.contentModificationDate else { continue }
            guard mtime < cutoff else { continue }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            do {
                try fm.removeItem(at: url)
                deleted += 1
                totalBytes += Int64(size)
            } catch {
                NSLog("[RecoveryCleanup] ⚠️ Failed to delete %@: %@",
                      url.lastPathComponent, error.localizedDescription)
            }
        }
        if deleted > 0 {
            NSLog("[RecoveryCleanup] ✅ Pruned %d wav files (%.1f MB) older than 7d",
                  deleted, Double(totalBytes) / 1_048_576.0)
        }
    }

    // MARK: - ITER-053.1 screen-history retention

    /// Janitor pass over the screen-intelligence store: raw OCR rows
    /// (ScreenContext) and Rewind observations past their retention windows
    /// are deleted. Runs at launch + every 12h; also callable from Settings.
    /// Failure mode is a logged warning — never blocks startup.
    func pruneScreenHistory() {
        let settings = AppSettings.shared
        let ctx = ModelContext(historyService.modelContainer)
        do {
            let deleted = try ScreenRetention.prune(
                in: ctx,
                rawDays: settings.screenRetentionDays,
                observationDays: settings.observationRetentionDays
            )
            if deleted.contexts + deleted.observations > 0 {
                NSLog("[ScreenRetention] ✅ Pruned %d OCR rows (>%dd) + %d observations (>%dd)",
                      deleted.contexts, settings.screenRetentionDays,
                      deleted.observations, settings.observationRetentionDays)
            }
        } catch {
            NSLog("[ScreenRetention] ⚠️ prune failed: %@", error.localizedDescription)
        }
    }

    // MARK: - ITER-026 calendar-task migration

    /// Idempotent one-time migration of `meetingSilenceStopMinutes`. Older
    /// builds shipped 10 min as default; ITER-026 v2 lowers to 3 min so
    /// back-to-back calls stop merging into one zombie recording. Run at
    /// launch under a flag so user-tweaked values are preserved (only
    /// rewrite if the stored value matches the legacy default of 10).
    private func migrateSilenceStopMinutesOnce() {
        guard !AppSettings.shared.didMigrateSilenceStop else { return }
        if AppSettings.shared.meetingSilenceStopMinutes >= 9.5 {
            AppSettings.shared.meetingSilenceStopMinutes = 3
            NSLog("[ITER-026] ✅ Migrated meetingSilenceStopMinutes 10 → 3")
        }
        AppSettings.shared.didMigrateSilenceStop = true
    }

    /// Idempotent one-time cleanup: dismiss every committed `TaskItem` whose
    /// `sourceApp == "Calendar"`. Belt + suspenders: also catches rows where
    /// `sourceApp` is unexpectedly nil/empty but `dueAt != nil && conversationId == nil`
    /// (the calendar-pipe's signature: hard-due, no transcript origin).
    /// Voice-extracted tasks always have a `conversationId` so they survive.
    private func migrateCalendarTasksOnce() {
        guard !AppSettings.shared.didMigrateCalendarTasks else { return }
        let ctx = ModelContext(historyService.modelContainer)
        let desc = FetchDescriptor<TaskItem>(
            predicate: #Predicate { !$0.isDismissed && !$0.completed }
        )
        guard let all = try? ctx.fetch(desc) else { return }
        var dismissed = 0
        for t in all {
            let isCalendarSource = (t.sourceApp == "Calendar")
            let looksLikeOrphanCalendar = (t.conversationId == nil && t.dueAt != nil && (t.sourceApp == nil || t.sourceApp?.isEmpty == true))
            if isCalendarSource || looksLikeOrphanCalendar {
                t.isDismissed = true
                t.status = "dismissed"
                t.updatedAt = Date()
                dismissed += 1
            }
        }
        if dismissed > 0 {
            try? ctx.save()
            NSLog("[ITER-026] ✅ Dismissed %d legacy calendar-derived tasks", dismissed)
        }
        AppSettings.shared.didMigrateCalendarTasks = true
    }

    // MARK: - URL Scheme Handler

    /// Every link of this app's scheme macOS hands it goes to the inbox, which holds it until the launch can act on
    /// links (`LinkInbox`) and then hands it to `handle(link:)`.
    @objc private func handleURLEvent(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        guard let urlString = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: urlString),
              url.scheme == AppIdentity.current.urlScheme
        else {
            NSLog("[DeepLink] Invalid URL received")
            return
        }
        linkInbox.receive(url)
    }

    /// A link the app can act on now: a sign-in link goes through A3's rules (SignInLink).
    private func handle(link url: URL) {
        guard url.host == "auth",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let token = components.queryItems?.first(where: { $0.name == "token" })?.value
        else {
            NSLog("[DeepLink] Invalid URL received")
            return
        }

        NSLog("[DeepLink] Received auth deep link")  // AUD-025: no token material in logs
        // A3 — a link signs in only when the app expects it; any other is looked
        // up and asked about first (SignInLink).
        let link = SignInLink(
            account: { await LicenseService.shared.account(ofSignInToken: $0) },
            signedInEmail: { LicenseService.shared.email },
            confirm: { SignInLink.ask($0) },
            signIn: { token in
                // The activation's own answer: the server accepted the token. A
                // keychain that refused to keep it changes the banner, not that
                // answer — the press is spent either way (A3).
                let authenticated = await LicenseService.shared.activate(token: token)
                // Don't yank the user across Spaces/displays. After a web sign-in the
                // browser is frontmost on its own Space; force-activating the app and
                // opening the main window here threw the user onto the window's Space
                // ("it threw me to the first screen, though the app was on the second"). Surface the
                // result as a banner instead — its canJoinAllSpaces panel shows
                // wherever the user currently is, and tapping it opens the app.
                let lic = LicenseService.shared
                if let banner = SignInBannerDecision.resolve(
                    isPro: lic.isPro, hasCloudDictation: lic.hasCloudDictation, lastError: lic.lastError, email: lic.email,
                    unsavedStatus: lic.unsavedSignIn
                ) {
                    NotificationService.shared.postSignInResult(title: banner.title, body: banner.body)
                }
                return authenticated
            },
            refuse: { NotificationService.shared.postSignInResult(title: "Sign-in failed", body: $0) })
        Task { await link.handle(token: token) }
    }
}
