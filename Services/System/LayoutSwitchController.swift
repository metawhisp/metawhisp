import AppKit
import ApplicationServices
import Carbon
import Foundation

/// Boundary around the focused-text mutation path. It permits controller
/// dispatch to be tested without reading or changing any live editor text.
/// `isStillCurrent` answers "does this correction still belong to the keystroke
/// that asked for it?". The gateway holds a LIVE SELECTION in the user's
/// document across an async round trip, so it must ask again at every
/// checkpoint — before selecting, before copying, and immediately before the
/// paste is posted. See `LayoutTypingRaceTests`.
@MainActor
protocol LayoutTextCorrecting: AnyObject {
    func replaceTokenBeforeCaret(
        expectedToken: String,
        trailingText: String,
        replacement: String,
        isStillCurrent: @escaping @MainActor () -> Bool
    ) async -> FocusedTextGateway.ReplacementOutcome

    func correctSelectedTextOrCurrentLine(
        typedIn source: KeyboardLayout,
        mapper: KeyboardLayoutMapper,
        isStillCurrent: @escaping @MainActor () -> Bool
    ) async -> FocusedTextGateway.ManualCorrectionOutcome
}

extension FocusedTextGateway: LayoutTextCorrecting {}

/// Boundary around the two supported macOS input sources. The production
/// implementation remains `InputSourceService`; tests use an in-memory spy.
@MainActor
protocol LayoutInputSourceManaging: AnyObject {
    func currentLayout() -> KeyboardLayout?
    @discardableResult func select(_ layout: KeyboardLayout) -> Bool
}

extension InputSourceService: LayoutInputSourceManaging {}

/// Recognises two clean Shift press/release cycles. The timestamp unit is
/// monotonic nanoseconds since startup.
struct LayoutDoubleShiftDetector {
    private let maximumIntervalNanoseconds: UInt64
    private var firstReleaseTimestamp: UInt64?
    private var shiftIsPressed = false
    private var ignoresNextShiftRelease = false

    init(maximumIntervalNanoseconds: UInt64 = 400_000_000) {
        self.maximumIntervalNanoseconds = maximumIntervalNanoseconds
    }

    mutating func recordShiftPress() {
        guard !ignoresNextShiftRelease else { return }
        shiftIsPressed = true
    }

    mutating func recordShiftRelease(atNanoseconds timestamp: UInt64) -> Bool {
        if ignoresNextShiftRelease {
            ignoresNextShiftRelease = false
            shiftIsPressed = false
            firstReleaseTimestamp = nil
            return false
        }
        guard shiftIsPressed else {
            firstReleaseTimestamp = nil
            return false
        }
        shiftIsPressed = false
        guard let firstReleaseTimestamp,
              timestamp >= firstReleaseTimestamp,
              timestamp - firstReleaseTimestamp <= maximumIntervalNanoseconds else {
            self.firstReleaseTimestamp = timestamp
            return false
        }

        self.firstReleaseTimestamp = nil
        return true
    }

    mutating func interrupt(ignoringNextShiftRelease: Bool = false) {
        firstReleaseTimestamp = nil
        shiftIsPressed = false
        ignoresNextShiftRelease = ignoringNextShiftRelease
    }
}

/// One word retained only in RAM until its separator arrives.
struct LayoutBufferedToken: Equatable {
    let token: String
    let convertedToken: String
    let source: KeyboardLayout
    let trailingText: String
}

struct LayoutWordBuffer {
    private let maxTokenLength: Int
    private var token = ""
    private var convertedToken = ""
    private var tokenSource: KeyboardLayout?

    init(maxTokenLength: Int = 24) {
        self.maxTokenLength = maxTokenLength
    }

    mutating func record(
        _ typedText: String,
        keyCode: UInt16? = nil,
        flags: NSEvent.ModifierFlags = [],
        source: KeyboardLayout,
        mapper: KeyboardLayoutMapper = .russianEnglish
    ) -> LayoutBufferedToken? {
        guard typedText.count == 1, let character = typedText.first else {
            reset()
            return nil
        }

        let targetCharacter: Character?
        if let keyCode {
            guard let translation = mapper.translation(
                for: keyCode,
                shifted: flags.contains(.shift),
                capsLock: flags.contains(.capsLock),
                from: source
            ), translation.source == character else {
                reset()
                return nil
            }
            targetCharacter = translation.target
        } else {
            targetCharacter = mapper.convert(String(character), from: source)?.first
        }

        if character.isLetter || targetCharacter?.isLetter == true {
            guard let targetCharacter else {
                reset()
                return nil
            }
            guard tokenSource == nil || tokenSource == source else {
                reset()
                return nil
            }
            guard token.count < maxTokenLength else {
                reset()
                return nil
            }

            tokenSource = source
            token.append(character)
            convertedToken.append(targetCharacter)
            return nil
        }

        guard Self.isSeparator(character),
              let tokenSource,
              tokenSource == source,
              !token.isEmpty else {
            reset()
            return nil
        }

        defer { reset() }
        return LayoutBufferedToken(
            token: token,
            convertedToken: convertedToken,
            source: source,
            trailingText: typedText
        )
    }

    mutating func reset() {
        token = ""
        convertedToken = ""
        tokenSource = nil
    }

    private static func isSeparator(_ character: Character) -> Bool {
        character.isWhitespace || character.isPunctuation
    }
}

/// Reads only the minimum current-focus metadata required to keep secure and
/// excluded targets out of the automatic buffer entirely.
struct LayoutInputContextIdentity: Equatable {
    let processIdentifier: pid_t
    let focusedElementHash: CFHashCode
}

/// A missing focused element can mean the app has not yet exposed its tree. Request that tree off
/// the event-monitor path, then wait for a fresh focus read before admitting keystrokes.
@MainActor
final class LayoutFocusAccess {
    struct Application: Equatable, Sendable {
        let pid: pid_t
        let launched: Date?
        let bundleID: String?
    }

    private let requestPreparation: (Application) -> Void
    private var currentApplication: Application?
    private var requested = false

    init(requestPreparation: @escaping (Application) -> Void) {
        self.requestPreparation = requestPreparation
    }

    func read<Element>(in application: Application, ownBundleID: String?, secureInput: Bool,
                       safetyPolicy: LayoutSafetyPolicy = .default,
                       readFocused: () -> Element?) -> Element? {
        if currentApplication != application {
            currentApplication = application
            requested = false
        }
        guard Self.permits(application, ownBundleID: ownBundleID, secureInput: secureInput,
                           safetyPolicy: safetyPolicy) else { return nil }
        if let focused = readFocused() { return focused }
        guard !requested, application.launched != nil else { return nil }
        requested = true
        requestPreparation(application)
        return nil
    }

    static func permits(_ application: Application, ownBundleID: String?, secureInput: Bool,
                        safetyPolicy: LayoutSafetyPolicy) -> Bool {
        !secureInput && application.pid != ProcessInfo.processInfo.processIdentifier
            && application.bundleID != ownBundleID
            && safetyPolicy.permits(bundleIdentifier: application.bundleID, isSecureField: false)
    }

    nonisolated static func isStillEligible(_ application: Application) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        return front.processIdentifier == application.pid && front.launchDate == application.launched
            && front.bundleIdentifier == application.bundleID && !IsSecureEventInputEnabled() && AXIsProcessTrusted()
    }

    nonisolated static func requestManualAccess(in application: Application) {
        guard isStillEligible(application) else { return }
        let app = AXUIElementCreateApplication(application.pid)
        guard AXUIElementSetMessagingTimeout(app, 0.25) == .success, isStillEligible(application) else { return }
        AccessibilityAccess.requestManual(on: app)
    }
}

@MainActor
enum LayoutCaptureSafetyGate {
    private static let access = LayoutFocusAccess { application in
        Task.detached(priority: .userInitiated) { LayoutFocusAccess.requestManualAccess(in: application) }
    }

    /// Workspace notifications only schedule work. An already focused app does not use up its request.
    static func prepareCurrentApplication() {
        guard let front = NSWorkspace.shared.frontmostApplication else { return }
        let application = Self.application(in: front)
        guard LayoutFocusAccess.permits(application, ownBundleID: Bundle.main.bundleIdentifier,
                                        secureInput: IsSecureEventInputEnabled(), safetyPolicy: .default) else { return }
        Task.detached(priority: .userInitiated) {
            guard LayoutFocusAccess.isStillEligible(application) else { return }
            var pid: pid_t = 0
            if let focused = AccessibilityAccess.focusedElement(),
               AXUIElementGetPid(focused, &pid) == .success, pid == application.pid { return }
            await requestIfStillFrontmost(application)
        }
    }

    private static func requestIfStillFrontmost(_ application: LayoutFocusAccess.Application) {
        guard LayoutFocusAccess.isStillEligible(application) else { return }
        let _: AXUIElement? = access.read(in: application, ownBundleID: Bundle.main.bundleIdentifier,
                                          secureInput: IsSecureEventInputEnabled()) { nil }
    }

    static func currentContextIdentity(
        safetyPolicy: LayoutSafetyPolicy = .default
    ) -> LayoutInputContextIdentity? {
        guard let front = NSWorkspace.shared.frontmostApplication,
              let focused = readFocus(in: front, safetyPolicy: safetyPolicy, readFocused: AccessibilityAccess.focusedElement),
              NSWorkspace.shared.frontmostApplication == front,
              LayoutFocusedElementSafety.permits(focused, in: front, safetyPolicy: safetyPolicy) else { return nil }
        return LayoutInputContextIdentity(processIdentifier: front.processIdentifier, focusedElementHash: CFHash(focused))
    }

    private static func readFocus(in front: NSRunningApplication, safetyPolicy: LayoutSafetyPolicy,
                                  readFocused: () -> AXUIElement?) -> AXUIElement? {
        access.read(in: application(in: front), ownBundleID: Bundle.main.bundleIdentifier,
                    secureInput: IsSecureEventInputEnabled(), safetyPolicy: safetyPolicy, readFocused: readFocused)
    }

    private static func application(in front: NSRunningApplication) -> LayoutFocusAccess.Application {
        .init(pid: front.processIdentifier, launched: front.launchDate, bundleID: front.bundleIdentifier)
    }
}

/// Global listen-only input controller for the conservative automatic path.
///
/// It never suppresses events and never logs text. Exact text replacement is
/// delegated to `FocusedTextGateway`, which revalidates the focused field.
@MainActor
final class LayoutSwitchController {
    enum State: String, Equatable {
        case disabled
        case needsAccessibility
        case unavailable
        case active
    }

    private let confidenceEngine: LayoutConfidenceEngine
    private let textGateway: any LayoutTextCorrecting
    private let inputSourceService: any LayoutInputSourceManaging
    private let isKnownWord: (String, KeyboardLayout) -> Bool
    private let permitsInputCapture: @MainActor () -> Bool
    private let inputContextIdentity: @MainActor () -> LayoutInputContextIdentity?
    private let prepareInputContext: @MainActor () -> Void
    /// Whether macOS trusts us for Accessibility; injected so the rule is
    /// testable (ITER-075 step 0, US-0.3).
    private let isTrusted: @MainActor () -> Bool
    private var wordBuffer = LayoutWordBuffer()
    private var doubleShiftDetector = LayoutDoubleShiftDetector()
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var appActivationObserver: NSObjectProtocol?
    /// Held only until the target application commits the separator event.
    /// No text is persisted or logged.
    private var correctionTask: Task<Void, Never>?
    private var correctionIsInFlight = false
    private var didObserveInput = false
    private var lastInputContextIdentity: LayoutInputContextIdentity?
    /// Bumped by every text-producing key event. A correction is stamped with
    /// the value it was scheduled at; once the user types again the stamp is
    /// stale and the correction must not touch the document. Modifier-only
    /// events deliberately do NOT bump it — reaching for Shift to start the
    /// next word inserts nothing and cannot eat a selection.
    private var inputGeneration: UInt64 = 0
    var onAutomaticCorrection: ((LayoutCorrection) -> Void)?

    init(confidenceEngine: LayoutConfidenceEngine = LayoutConfidenceEngine()) {
        SystemLayoutLexicon.shared.warmUp()
        self.confidenceEngine = confidenceEngine
        self.textGateway = FocusedTextGateway()
        self.inputSourceService = InputSourceService()
        self.isKnownWord = { word, language in
            SystemLayoutLexicon.shared.contains(word, language: language)
        }
        self.permitsInputCapture = { true }
        self.inputContextIdentity = { LayoutCaptureSafetyGate.currentContextIdentity() }
        self.prepareInputContext = { LayoutCaptureSafetyGate.prepareCurrentApplication() }
        self.isTrusted = { AXIsProcessTrusted() }
    }

    init(
        confidenceEngine: LayoutConfidenceEngine = LayoutConfidenceEngine(),
        textGateway: any LayoutTextCorrecting,
        inputSourceService: any LayoutInputSourceManaging,
        isKnownWord: ((String, KeyboardLayout) -> Bool)? = nil,
        permitsInputCapture: @escaping @MainActor () -> Bool = { true },
        inputContextIdentity: @escaping @MainActor () -> LayoutInputContextIdentity? = {
            LayoutInputContextIdentity(processIdentifier: 0, focusedElementHash: 0)
        },
        isTrusted: @escaping @MainActor () -> Bool = { AXIsProcessTrusted() }
    ) {
        SystemLayoutLexicon.shared.warmUp()
        self.confidenceEngine = confidenceEngine
        self.textGateway = textGateway
        self.inputSourceService = inputSourceService
        self.isKnownWord = isKnownWord ?? { word, language in
            SystemLayoutLexicon.shared.contains(word, language: language)
        }
        self.permitsInputCapture = permitsInputCapture
        self.inputContextIdentity = inputContextIdentity
        self.prepareInputContext = {}
        self.isTrusted = isTrusted
    }

    @discardableResult
    func start() -> State {
        stop()
        guard Self.shouldObserveInput(
            featureEnabled: AppSettings.shared.layoutFixEnabled && AppSettings.shared.globalInputEnabled,
            automaticEnabled: AppSettings.shared.layoutFixAutoEnabled,
            doubleShiftEnabled: AppSettings.shared.layoutFixDoubleShiftEnabled
        ) else {
            return .disabled
        }
        guard isTrusted() else {
            return .needsAccessibility
        }

        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.observeKeyDown(event)
        }
        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.observeFlagsChanged(event)
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.observeKeyDown(event)
            return event
        }
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.observeFlagsChanged(event)
            return event
        }

        guard globalKeyMonitor != nil,
              globalFlagsMonitor != nil,
              localKeyMonitor != nil,
              localFlagsMonitor != nil else {
            stop()
            return .unavailable
        }
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.prepareInputContext() }
        }
        prepareInputContext()
        return .active
    }

    func stop() {
        if let appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivationObserver)
            self.appActivationObserver = nil
        }
        correctionTask?.cancel()
        correctionTask = nil
        correctionIsInFlight = false
        wordBuffer.reset()
        doubleShiftDetector.interrupt()
        for monitor in [globalKeyMonitor, localKeyMonitor, globalFlagsMonitor, localFlagsMonitor] {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }
        globalKeyMonitor = nil
        localKeyMonitor = nil
        globalFlagsMonitor = nil
        localFlagsMonitor = nil
        didObserveInput = false
        lastInputContextIdentity = nil
    }

    private func observeKeyDown(_ event: NSEvent) {
        recordObservedInputOnce()
        handleKeyDown(
            text: event.characters ?? "",
            keyCode: event.keyCode,
            flags: event.modifierFlags
        )
    }

    private func observeFlagsChanged(_ event: NSEvent) {
        recordObservedInputOnce()
        handleFlagsChanged(
            keyCode: event.keyCode,
            flags: event.modifierFlags,
            timestamp: UInt64(event.timestamp * 1_000_000_000)
        )
    }

    private func recordObservedInputOnce() {
        guard !didObserveInput else { return }
        didObserveInput = true
        NSLog("[LayoutFix] Input monitor observed an event; contents are never logged")
    }

    func handleKeyDown(
        text: String,
        keyCode: UInt16? = nil,
        flags: NSEvent.ModifierFlags
    ) {
        inputGeneration &+= 1
        doubleShiftDetector.interrupt(
            ignoringNextShiftRelease: flags.contains(.shift)
        )
        guard AppSettings.shared.layoutFixEnabled,
              AppSettings.shared.layoutFixAutoEnabled,
              flags.intersection([.command, .control, .option]).isEmpty,
              synchronizeInputContext(),
              let source = inputSourceService.currentLayout() else {
            wordBuffer.reset()
            return
        }

        guard let bufferedToken = wordBuffer.record(
                  text,
                  keyCode: keyCode,
                  flags: flags,
                  source: source,
                  mapper: .russianEnglish
              ),
              let correction = confidenceEngine.automaticCorrection(
                  for: bufferedToken.token,
                  convertedTo: bufferedToken.convertedToken,
                  typedIn: bufferedToken.source,
                  isKnownWord: isKnownWord
              ) else {
            return
        }

        NSLog("[LayoutFix] Automatic candidate: token=%d chars, replacement=%d chars, %@ -> %@", bufferedToken.token.count, correction.replacement.count, bufferedToken.source.rawValue, correction.targetLayout.rawValue)
        scheduleAutomaticCorrection(
            bufferedToken: bufferedToken,
            correction: correction
        )
    }

    static func shouldObserveInput(
        featureEnabled: Bool,
        automaticEnabled: Bool,
        doubleShiftEnabled: Bool
    ) -> Bool {
        featureEnabled && (automaticEnabled || doubleShiftEnabled)
    }

    private func synchronizeInputContext() -> Bool {
        guard permitsInputCapture(),
              let currentIdentity = inputContextIdentity() else {
            wordBuffer.reset()
            doubleShiftDetector.interrupt()
            lastInputContextIdentity = nil
            return false
        }
        if let lastInputContextIdentity,
           lastInputContextIdentity != currentIdentity {
            wordBuffer.reset()
            doubleShiftDetector.interrupt()
        }
        lastInputContextIdentity = currentIdentity
        return true
    }

    /// `NSEvent`'s global monitor can run before the focused app has inserted
    /// the separator. Delay one short run-loop turn, then let the gateway
    /// revalidate the AX text and caret before it edits anything.
    private func scheduleAutomaticCorrection(
        bufferedToken: LayoutBufferedToken,
        correction: LayoutCorrection
    ) {
        guard !correctionIsInFlight else {
            NSLog("[LayoutFix] Automatic correction skipped: another correction is active")
            return
        }
        let scheduledGeneration = inputGeneration
        correctionTask?.cancel()
        correctionTask = Task { @MainActor [weak self] in
            NSLog("[LayoutFix] Automatic correction queued")
            do {
                try await Task.sleep(for: .milliseconds(16))
            } catch {
                NSLog("[LayoutFix] Automatic correction cancelled before dispatch")
                return
            }
            guard !Task.isCancelled, let self else { return }
            // The user typed on during the delay. Their next character would
            // land inside the window where the word is selected, so the
            // correction is already obsolete — drop it before touching text.
            guard self.inputGeneration == scheduledGeneration else {
                NSLog("[LayoutFix] Automatic correction dropped: typing continued")
                return
            }
            self.correctionIsInFlight = true
            defer {
                self.correctionIsInFlight = false
                self.correctionTask = nil
            }
            NSLog("[LayoutFix] Automatic correction dispatch started")
            await self.applyAutomaticCorrection(
                bufferedToken: bufferedToken,
                correction: correction,
                scheduledGeneration: scheduledGeneration
            )
        }
    }

    private func applyAutomaticCorrection(
        bufferedToken: LayoutBufferedToken,
        correction: LayoutCorrection,
        scheduledGeneration: UInt64,
        retriesRemaining: Int = 1
    ) async {
        let outcome = await textGateway.replaceTokenBeforeCaret(
            expectedToken: bufferedToken.token,
            trailingText: bufferedToken.trailingText,
            replacement: correction.replacement,
            isStillCurrent: { [weak self] in
                self?.inputGeneration == scheduledGeneration
            }
        )
        if case .skipped(.staleTarget) = outcome, retriesRemaining > 0 {
            // Some editors publish the separator to Accessibility a little
            // after the key event. Retry that read once; every other failure
            // remains a safe no-op.
            do {
                try await Task.sleep(for: .milliseconds(64))
            } catch {
                return
            }
            guard !Task.isCancelled, inputGeneration == scheduledGeneration else { return }
            await applyAutomaticCorrection(
                bufferedToken: bufferedToken,
                correction: correction,
                scheduledGeneration: scheduledGeneration,
                retriesRemaining: retriesRemaining - 1
            )
            return
        }

        guard outcome == .replaced else {
            if case let .skipped(reason) = outcome {
                NSLog("[LayoutFix] Automatic replacement skipped: %@", reason.rawValue)
            }
            return
        }

        if AppSettings.shared.layoutFixSwitchInputSource {
            _ = inputSourceService.select(correction.targetLayout)
        }
        NSLog("[LayoutFix] Automatic replacement applied")
        NSLog("[LayoutFix] Automatic replacement applied: %d chars, target=%@", correction.replacement.count, correction.targetLayout.rawValue)
        onAutomaticCorrection?(correction)
    }

    func handleFlagsChanged(
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags,
        timestamp: UInt64
    ) {
        guard AppSettings.shared.layoutFixEnabled,
              AppSettings.shared.layoutFixDoubleShiftEnabled,
              synchronizeInputContext() else {
            doubleShiftDetector.interrupt()
            return
        }

        let isShiftKey = keyCode == UInt16(kVK_Shift) || keyCode == UInt16(kVK_RightShift)
        guard isShiftKey else {
            doubleShiftDetector.interrupt(
                ignoringNextShiftRelease: flags.contains(.shift)
            )
            return
        }
        let conflictingModifiers = flags.intersection([
            .command, .control, .option, .capsLock, .function
        ])
        guard conflictingModifiers.isEmpty else {
            doubleShiftDetector.interrupt(
                ignoringNextShiftRelease: flags.contains(.shift)
            )
            return
        }
        if flags.contains(.shift) {
            doubleShiftDetector.recordShiftPress()
            return
        }
        guard
              doubleShiftDetector.recordShiftRelease(atNanoseconds: timestamp) else {
            return
        }

        NSLog("[LayoutFix] Double Shift gesture detected")
        NSLog("[LayoutFix] Double Shift input source: %@", inputSourceService.currentLayout()?.rawValue ?? "unsupported — gesture ignored")
        wordBuffer.reset()
        guard let source = inputSourceService.currentLayout() else { return }
        guard !correctionIsInFlight else {
            NSLog("[LayoutFix] Manual correction skipped: another correction is active")
            return
        }
        let scheduledGeneration = inputGeneration
        correctionTask?.cancel()
        correctionTask = nil
        correctionIsInFlight = true
        correctionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.correctionIsInFlight = false
                self.correctionTask = nil
            }
            NSLog("[LayoutFix] Manual correction dispatch started")
            let outcome = await self.textGateway.correctSelectedTextOrCurrentLine(
                typedIn: source,
                mapper: .russianEnglish,
                isStillCurrent: { [weak self] in
                    self?.inputGeneration == scheduledGeneration
                }
            )
            guard case let .corrected(correction) = outcome else {
                if case let .skipped(reason) = outcome {
                    NSLog("[LayoutFix] Manual replacement skipped: %@", reason.rawValue)
                }
                return
            }

            if AppSettings.shared.layoutFixSwitchInputSource {
                _ = self.inputSourceService.select(correction.targetLayout)
            }
            self.onAutomaticCorrection?(correction)
            NSLog("[LayoutFix] Manual replacement applied: %d chars, target=%@", correction.replacement.count, correction.targetLayout.rawValue)
        }
    }
}
