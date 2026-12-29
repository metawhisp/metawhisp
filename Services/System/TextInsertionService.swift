import AppKit
import Carbon
import Foundation

/// Prevents a delayed restoration from overwriting a copy made by the user or
/// another process after a temporary layout-correction paste.
struct PasteboardRestorationGuard {
    static func shouldRestore(currentChangeCount: Int, expectedChangeCount: Int) -> Bool {
        currentChangeCount == expectedChangeCount
    }
}

/// A copied selection must exactly match the range that the caller intended
/// to replace. This prevents a stale selection or old clipboard value from
/// being pasted over unrelated text.
struct SelectionCopyValidation {
    static func matches(copiedText: String?, expectedText: String) -> Bool {
        copiedText == expectedText
    }
}

/// Owns a temporary replacement value on the pasteboard. The original
/// representations stay in RAM and are restored only if nothing else copied
/// over the replacement in the meantime.
final class PasteboardReplacementTransaction {
    private let pasteboard: NSPasteboard
    private let snapshot: PasteboardSnapshot
    private var ownedChangeCount: Int?

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
        self.snapshot = PasteboardSnapshot(pasteboard: pasteboard)
    }

    @discardableResult
    func prepare(replacement: String) -> Bool {
        guard TextInsertionService.writeToClipboardVerified(replacement, to: pasteboard) else {
            return false
        }
        markCurrentContentsAsOwned()
        return true
    }

    func beginSelectionCopy() {
        pasteboard.clearContents()
        markCurrentContentsAsOwned()
    }

    /// The target application's copy normally takes ownership once. A caller
    /// with a known copy protocol may specify its exact number of changes;
    /// every other generation must be left alone. Layout correction keeps
    /// the one-change default.
    @discardableResult
    func acknowledgeSelectionCopy(expectedChanges: Int = 1, logChanges: Bool = false) -> Bool {
        let observedChangeCount = pasteboard.changeCount
        guard let ownedChangeCount else { return false }
        if logChanges {
            NSLog("[Clipboard] selection copy ownership changes=%d expected=%d",
                  observedChangeCount - ownedChangeCount, expectedChanges)
        }
        guard observedChangeCount == ownedChangeCount + expectedChanges else {
            return false
        }
        self.ownedChangeCount = observedChangeCount
        return true
    }

    func stillOwns(contents: String) -> Bool {
        guard let ownedChangeCount,
              pasteboard.changeCount == ownedChangeCount else {
            return false
        }
        return pasteboard.string(forType: .string) == contents
    }

    private func markCurrentContentsAsOwned() {
        ownedChangeCount = pasteboard.changeCount
    }

    func restoreIfOwned() {
        guard let ownedChangeCount,
              PasteboardRestorationGuard.shouldRestore(
                  currentChangeCount: pasteboard.changeCount,
                  expectedChangeCount: ownedChangeCount
              ) else {
            return
        }
        _ = snapshot.restore(to: pasteboard)
    }
}

/// Keeps all available clipboard representations in RAM briefly. It is
/// intentionally not persisted or logged.
private struct PasteboardSnapshot {
    private let items: [NSPasteboardItem]

    init(pasteboard: NSPasteboard) {
        items = (pasteboard.pasteboardItems ?? []).map { original in
            let copy = NSPasteboardItem()
            for type in original.types {
                if let data = original.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        }
    }

    @discardableResult
    func restore(to pasteboard: NSPasteboard) -> Bool {
        pasteboard.clearContents()
        guard !items.isEmpty else { return true }
        return pasteboard.writeObjects(items)
    }
}

/// Inserts transcribed text into the active application.
/// Always copies to clipboard. If Accessibility is granted, also simulates Cmd+V.
final class TextInsertionService {

    /// What a paste needs from the system (TASK-74 step 1); tests replace it.
    struct System {
        var frontmost: () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication }
        /// Whether an app is MetaWhisp itself: a dictation begun in one of its windows is pasted there.
        var isMetaWhisp: (NSRunningApplication) -> Bool = { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        /// MetaWhisp's own process: the target when one of its text fields holds the caret, in front or not.
        var metaWhisp: () -> NSRunningApplication? = { NSRunningApplication.current }
        /// Whether one of MetaWhisp's own text fields holds the caret: the user was typing in MetaWhisp, wherever it is.
        /// A MetaWhisp window holding the keyboard without one (the menu-bar popover's Record button) is not a place the
        /// user typed in.
        var metaWhispHoldsCaret: () -> Bool = { (NSApp?.keyWindow?.firstResponder as? NSText)?.isEditable == true }
        /// Whether one of MetaWhisp's own windows takes the keyboard — a ⌘V sent now would land in it.
        var metaWhispHasKeyWindow: () -> Bool = { NSApp?.keyWindow != nil }
        var trusted: () -> Bool = { AXIsProcessTrusted() }
        var writeClipboard: (String) -> Bool = { TextInsertionService.writeToClipboardVerified($0) }
        var activate: (NSRunningApplication) -> Void = { _ = $0.activate() }
        var isRunning: (NSRunningApplication) -> Bool = { !$0.isTerminated }
        var postPaste: () -> Bool = { TextInsertionService.postCommandPaste() }
        var wait: (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    }

    private let system: System

    init(system: System = System()) {
        self.system = system
    }

    /// The app that was active before MetaWhisp took focus (for restoring focus before paste).
    /// The app the paste goes to; Target reads its place from it (ITER-085).
    private(set) var previousApp: NSRunningApplication?

    /// Remember the app in front as the recording starts: the dictation is pasted there.
    /// Every recording start replaces the target, MetaWhisp itself included (its own windows take a dictation like any
    /// app); with no app in front and no MetaWhisp text field holding the caret there is none and the text stays on the
    /// clipboard. Keeping the last dictation's app pasted this one there (final speed review, P1; owner 2026-12-19: paste
    /// where the dictation began). A MetaWhisp text field holding the caret is where the user was typing, app in front or
    /// not (re-review of the round-2 fix, P2: kept on purpose).
    func savePreviousApp() {
        // The caret decides where the dictation began: a MetaWhisp panel can hold it without coming to the front (the
        // meeting coach's question field), and then the app in front is not where the user was typing.
        previousApp = system.metaWhispHoldsCaret() ? system.metaWhisp() : system.frontmost()
        if let app = previousApp {
            NSLog("[TextInserter] Saved previous app: %@%@", app.localizedName ?? "?", system.isMetaWhisp(app) ? " (MetaWhisp itself)" : "")
        } else {
            NSLog("[TextInserter] No app in front — this dictation stays on the clipboard")
        }
    }

    /// Outcome of an `insertWhenSent(text:)` call. Fine-grained so callers can
    /// produce honest user-facing messages — `clipboardOnly` is "clipboard
    /// has the text, paste manually" while `clipboardFailed` is "we
    /// couldn't even put it on the clipboard, recover from History".
    enum InsertOutcome {
        case autoPasted          // clipboard verified + ⌘V CGEvent sent into the target
        case clipboardOnly       // clipboard verified; AX denied, target gone from the front, or ⌘V not sent
        case clipboardFailed     // NSPasteboard write failed even after retries
    }

    /// TASK-74 step 1 — puts `text` on the clipboard and sends ⌘V into the app the dictation began in, and returns once
    /// the ⌘V is sent, or why it was not.
    ///
    /// The target and the way in are fixed when the call starts: `previousApp` is shared, and the next recording's
    /// `savePreviousApp` would otherwise move the paste to wherever that one began. A target already in front, with no
    /// MetaWhisp window taking the keyboard, gets the ⌘V at once; any other is activated and given 0.2 s, as before.
    /// ⌘V goes to whichever window takes the keyboard: the app in front, or a MetaWhisp panel that took the keyboard
    /// without coming to the front (the meeting coach's question field). So right before ⌘V the target must still be
    /// in front and no MetaWhisp window may hold the keyboard — or, when the dictation began in MetaWhisp itself, one of
    /// its windows must; otherwise, and when there is no target or it has quit,
    /// nothing is pasted and the text stays on the clipboard. A ⌘V that cannot be made or sent is that same outcome.
    /// On the main thread: the pasteboard, the windows and the running apps are read where AppKit keeps them.
    @MainActor
    func insertWhenSent(text: String) async -> InsertOutcome {
        let target = previousApp.flatMap { system.isRunning($0) ? $0 : nil }
        let inFrontNow = target.map(keyboardReaches) ?? false
        guard system.writeClipboard(text) else {
            NSLog("[TextInserter] ❌ clipboard write FAILED after retries — text NOT on clipboard")
            return .clipboardFailed
        }
        NSLog("[TextInserter] ✅ Copied %d chars to clipboard (verified)", text.count)
        guard system.trusted() else {
            NSLog("[TextInserter] No accessibility — text on clipboard, user pastes manually")
            return .clipboardOnly
        }
        guard let target else {
            NSLog("[TextInserter] The app the dictation began in is %@ — text left on the clipboard, nothing pasted",
                  previousApp == nil ? "unknown" : "no longer running")
            return .clipboardOnly
        }
        if !inFrontNow {
            system.activate(target)
            NSLog("[TextInserter] Restoring focus to: %@", target.localizedName ?? "?")
            await system.wait(.milliseconds(200))
        }
        guard keyboardReaches(target) else {
            if system.isMetaWhisp(target) {
                NSLog("[TextInserter] no MetaWhisp window holds the keyboard — text left on the clipboard, nothing pasted")
            } else if !isInFront(target) {
                NSLog("[TextInserter] %@ is no longer in front — text left on the clipboard, nothing pasted",
                      target.localizedName ?? "?")
            } else {
                NSLog("[TextInserter] a MetaWhisp window holds the keyboard — text left on the clipboard, nothing pasted")
            }
            return .clipboardOnly
        }
        guard system.postPaste() else {
            NSLog("[TextInserter] ❌ Failed to create CGEvents — text left on the clipboard")
            return .clipboardOnly
        }
        NSLog("[TextInserter] ✅ Auto-pasted via Cmd+V%@", inFrontNow ? " (target already in front)" : "")
        return .autoPasted
    }

    private func isInFront(_ app: NSRunningApplication) -> Bool {
        system.frontmost()?.processIdentifier == app.processIdentifier
    }

    /// Whether a ⌘V sent now lands in `app`. An outside app must be in front with no MetaWhisp window holding the
    /// keyboard; for MetaWhisp itself one of its windows must hold it, in front or not (a non-activating panel).
    private func keyboardReaches(_ app: NSRunningApplication) -> Bool {
        system.isMetaWhisp(app) ? system.metaWhispHasKeyWindow() : isInFront(app) && !system.metaWhispHasKeyWindow()
    }

    /// Write `text` to NSPasteboard.general and verify it landed. Retries up
    /// to 3 times when:
    ///   - `setString` returns false (ownership lost mid-write), OR
    ///   - read-back doesn't match what we wrote (clipboard manager
    ///     overwrote between our write and read).
    /// Returns true only when the verified read-back matches `text`.
    /// Static so tests can call without an instance.
    static func writeToClipboardVerified(
        _ text: String,
        to pasteboard: NSPasteboard = .general,
        attempts: Int = 3
    ) -> Bool {
        for attempt in 1...attempts {
            pasteboard.clearContents()
            let writeOK = pasteboard.setString(text, forType: .string)
            // Tiny breath so any racing process gets a chance to land before
            // we read back. Empirically 5ms is enough on Apple Silicon — the
            // Universal Clipboard / pasteboard-manager polls run on ~50ms
            // cadence, so this either catches them on the same tick or our
            // re-write wins on the next attempt.
            usleep(5_000)
            let readBack = pasteboard.string(forType: .string)
            if writeOK, readBack == text {
                if attempt > 1 {
                    NSLog("[TextInserter] clipboard write succeeded on attempt %d", attempt)
                }
                return true
            }
            NSLog("[TextInserter] clipboard write attempt %d failed (writeOK=%@, readBackLen=%d expected=%d)",
                  attempt, writeOK ? "yes" : "no",
                  readBack?.count ?? -1, text.count)
        }
        return false
    }

    /// Replaces an AX-selected range only after a real Command-C confirms the
    /// target editor committed that exact selection. This follows the same
    /// copy-then-paste protocol used by layout switchers for rich editors
    /// which acknowledge AX writes without applying them.
    static func replaceVerifiedSelectionPreservingPasteboard(
        expectedText: String,
        replacement: String,
        targetIsStillFocused: () -> Bool
    ) async -> Bool {
        guard targetIsStillFocused() else { return false }

        let transaction = PasteboardReplacementTransaction()
        defer { transaction.restoreIfOwned() }

        let pasteboard = NSPasteboard.general
        transaction.beginSelectionCopy()
        guard postLayoutCommandKey(CGKeyCode(kVK_ANSI_C)) else { return false }
        NSLog("[LayoutFix] Selection copy requested")

        do {
            try await Task.sleep(for: .milliseconds(150))
        } catch {
            return false
        }

        // Claim our own copy BEFORE anything can bail out, so every failure
        // path below still restores the user's clipboard via the `defer`.
        let ownsCopy = transaction.acknowledgeSelectionCopy()
        let copiedText = pasteboard.string(forType: .string)
        guard targetIsStillFocused(),
              ownsCopy,
              SelectionCopyValidation.matches(copiedText: copiedText, expectedText: expectedText),
              transaction.prepare(replacement: replacement) else {
            return false
        }

        do {
            try await Task.sleep(for: .milliseconds(32))
        } catch {
            return false
        }

        guard targetIsStillFocused(),
              transaction.stillOwns(contents: replacement),
              postLayoutCommandKey(CGKeyCode(kVK_ANSI_V)) else {
            return false
        }
        NSLog("[LayoutFix] Selection paste requested")

        do {
            try await Task.sleep(for: .milliseconds(180))
        } catch {
            return false
        }
        return targetIsStillFocused()
    }

    @discardableResult
    static func postCommandPaste() -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
            return false
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand

        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }

    @discardableResult
    private static func postLayoutCommandKey(_ virtualKey: CGKeyCode) -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) else {
            return false
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cgAnnotatedSessionEventTap)
        keyUp.post(tap: .cgAnnotatedSessionEventTap)
        return true
    }
}
