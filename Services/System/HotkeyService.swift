import AppKit
import Foundation
import os

/// Detects Right Command / Right Option key taps as global hotkeys.
/// Right ⌥ also supports long-press (≥2s) for translating selected text.
@MainActor
final class HotkeyService: ObservableObject {
    private static let logger = Logger(subsystem: "com.metawhisp.app", category: "Hotkey")

    // NX_DEVICERCMDKEYMASK / NX_DEVICERALTKEYMASK from IOKit/IOLLEvent.h
    private static let rightCmdMask: UInt = 0x10
    private static let rightOptMask: UInt = 0x40

    private var onToggle: (() -> Void)?
    private var onPTTStart: (() -> Void)?
    private var onPTTStop: (() -> Void)?
    private var onTranslateToggle: (() -> Void)?
    private var onTranslateLongPress: (() -> Void)?
    /// Right ⌘ long-press (≥ `voiceQuestionHoldMs`) — voice question mode (starts recording).
    private var onVoiceQuestionStart: (() -> Void)?
    /// Right ⌘ release after long-press → stop recording + send to MetaChat.
    private var onVoiceQuestionStop: (() -> Void)?

    /// Right Cmd long-press state.
    private var rightCmdLongPressTimer: DispatchWorkItem?
    private var rightCmdLongPressFired = false
    private var flagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var keyMonitor: Any?
    private var localKeyMonitor: Any?

    // Right Cmd state
    private var rightCmdDown = false
    private var rightCmdDownTime: Date?
    private var otherKeysDuringRightCmd = false
    private var rightCmdHoldIsPTT: Bool?
    private var pttTimer: DispatchWorkItem?
    private var pttStarted = false

    // Right Option state
    private var rightOptDown = false
    private var rightOptDownTime: Date?
    private var otherKeysDuringRightOpt = false
    private var longPressTimer: DispatchWorkItem?
    private var longPressFired = false

    private let maxTapDuration: TimeInterval = 0.4
    private let longPressDuration: TimeInterval = 1.5

    private let schedule: (TimeInterval, DispatchWorkItem) -> Void
    private let clock: () -> Date

    init(schedule: @escaping (TimeInterval, DispatchWorkItem) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }, clock: @escaping () -> Date = Date.init) {
        self.schedule = schedule
        self.clock = clock
    }

    private var callbackDelivery: Task<Void, Never>?

    /// Snapshot the callback and serialize it after earlier key actions, off the monitor stack. The callback runs knowing
    /// when its key was pressed (`KeyPress.at`, TASK-74 step 0): the wait for the main thread counts in a dictation's time.
    private func deliver(_ callback: (() -> Void)?) {
        guard let callback else { return }
        let previous = callbackDelivery
        let pressed = eventAt ?? ContinuousClock.now
        callbackDelivery = Task { @MainActor in
            await previous?.value
            KeyPress.$at.withValue(pressed) { callback() }
        }
    }

    func waitForPendingCallbacks() async {
        await callbackDelivery?.value
    }

    func register(
        onToggle: @escaping () -> Void,
        onPTTStart: @escaping () -> Void,
        onPTTStop: @escaping () -> Void,
        onTranslateToggle: @escaping () -> Void,
        onTranslateLongPress: @escaping () -> Void,
        onVoiceQuestionStart: @escaping () -> Void,
        onVoiceQuestionStop: @escaping () -> Void
    ) {
        self.onToggle = onToggle
        self.onPTTStart = onPTTStart
        self.onPTTStop = onPTTStop
        self.onTranslateToggle = onTranslateToggle
        self.onTranslateLongPress = onTranslateLongPress
        self.onVoiceQuestionStart = onVoiceQuestionStart
        self.onVoiceQuestionStop = onVoiceQuestionStop

        // Global monitors — events going to OTHER apps
        flagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
        }
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] _ in
            guard let self else { return }
            if self.rightCmdDown { self.otherKeysDuringRightCmd = true }
            if self.rightOptDown { self.otherKeysDuringRightOpt = true }
        }
        // Local monitors — events going to OUR app (when popover/window has focus)
        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handleFlagsChanged(event)
            return event
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            // Don't interfere with standard text editing (Cmd+V/C/X/A/Z)
            if event.modifierFlags.contains(.command) { return event }
            if self.rightCmdDown { self.otherKeysDuringRightCmd = true }
            if self.rightOptDown { self.otherKeysDuringRightOpt = true }
            return event
        }
        NSLog("[HotkeyService] Right ⌘, Right ⌥ (tap+long-press) registered (global+local)")
        NSLog("[HotkeyService] monitors global=%@ local=%@ accessibilityTrusted=%@ — without Accessibility macOS delivers no global key events and every hotkey is silently dead", flagsMonitor != nil ? "ok" : "nil", localFlagsMonitor != nil ? "ok" : "nil", AXIsProcessTrusted() ? "yes" : "no")
    }

    private func handleFlagsChanged(_ event: NSEvent) {
        handleDeviceFlags(event.modifierFlags.rawValue & 0xFFFF,
                          at: Self.instant(ofEventAt: event.timestamp, uptime: ProcessInfo.processInfo.systemUptime, now: .now))
    }

    /// When the key event being handled happened (final speed review, P2): a main thread busy before the monitor ran
    /// still counts in a dictation's time. Nil outside an event's handling and for scheduled actions (long presses).
    private var eventAt: ContinuousClock.Instant?

    /// The moment an event happened, from its `timestamp` (seconds since startup, the clock of `systemUptime`): that
    /// many seconds before `now`. An event with no time (synthetic, 0) or one ahead of `uptime` counts from `now`.
    nonisolated static func instant(ofEventAt timestamp: TimeInterval, uptime: TimeInterval,
                                    now: ContinuousClock.Instant) -> ContinuousClock.Instant {
        guard timestamp > 0, timestamp <= uptime else { return now }
        return now - .seconds(uptime - timestamp)
    }

    /// The device modifier bits of a flags-changed event: `NX_DEVICERCMDKEYMASK`
    /// (0x10) and `NX_DEVICERALTKEYMASK` (0x40) live in the low bits.
    ///
    /// Split out of `handleFlagsChanged` so the tests can drive the Right ⌥
    /// and Right ⌘ state without an NSEvent.
    func handleDeviceFlags(_ deviceFlags: UInt, at instant: ContinuousClock.Instant? = nil) {
        eventAt = instant
        defer { eventAt = nil }
        // Right ⌘ — toggle or PTT depending on settings
        handleRightCmd(isDown: deviceFlags & Self.rightCmdMask != 0)
        // Right ⌥ — tap + long-press (dedicated handler)
        handleRightOpt(isDown: deviceFlags & Self.rightOptMask != 0)
    }

    /// A key outside the app's own shortcuts was pressed (ITER-076 P5).
    ///
    /// The meeting-help shortcut is a Carbon hot key: the app sees it as a
    /// hot key press and never as a key event. When the combo carries a
    /// Right ⌥ or Right ⌘, the modifier alone would read as a bare tap and
    /// fire the translate or dictation action — so the tap is marked as
    /// spoiled, exactly as the keyDown monitor does for a foreign key.
    func noteForeignKeyPress() {
        if rightCmdDown { otherKeysDuringRightCmd = true }
        if rightOptDown { otherKeysDuringRightOpt = true }
    }

    /// Right ⌘: Toggle mode = tap to start/stop. PTT mode = hold to record, release to stop.
    ///
    /// The switches decide on the way down whether the key is ours at all;
    /// a release in flight always completes, so a recording cannot outlive
    /// its key when a switch flips mid-hold (`HotkeyGates.tracksRightCommand`
    /// — in Push-to-Talk the hold IS dictation, so that switch alone decides).
    private func handleRightCmd(isDown: Bool) {
        let settings = AppSettings.shared
        let gates = HotkeyGates.current(settings)
        // A mode change applies to the next press, not the release of this hold.
        let isPTT = rightCmdHoldIsPTT ?? (settings.hotkeyMode == "pushToTalk")

        if isPTT {
            // Short taps (< 0.15s) are ignored — only sustained hold triggers recording
            if isDown && !rightCmdDown {
                guard gates.tracksRightCommand(pushToTalk: true) else { return }
                rightCmdDown = true
                rightCmdDownTime = clock()
                rightCmdHoldIsPTT = true
                pttStarted = false
                // Delay start — only fire if still held after 0.15s
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.rightCmdDown else { return }
                    // Re-read at fire time: dictation switched off inside
                    // the window never opens the mic.
                    guard HotkeyGates.current(AppSettings.shared).transcribe else { return }
                    guard let start = self.onPTTStart else { return }
                    self.pttStarted = true
                    NSLog("[HotkeyService] Right ⌘ PTT START (held)")
                    self.deliver(start)
                }
                pttTimer = work
                schedule(0.15, work)
            } else if !isDown && rightCmdDown {
                // Always complete a hold already in flight — whatever the
                // switches say now, the recording must stop with the key.
                let held = clock().timeIntervalSince(rightCmdDownTime ?? clock())
                rightCmdDown = false
                rightCmdDownTime = nil
                rightCmdHoldIsPTT = nil
                pttTimer?.cancel()
                pttTimer = nil
                let started = pttStarted
                pttStarted = false
                // Pair the callback delivered by this hold, regardless of elapsed time or gates.
                if started {
                    NSLog("[HotkeyService] Right ⌘ PTT STOP (held %.1fs)", held)
                    deliver(onPTTStop)
                } else {
                    NSLog("[HotkeyService] Right ⌘ PTT ignored short tap (%.2fs)", held)
                }
            }
        } else {
            // Toggle mode: tap < 0.4s = dictation toggle, long-press ≥ voiceQuestionHoldMs = voice question.
            handleRightCmdToggleMode(isDown: isDown, gates: gates)
        }
    }

    /// Right ⌘ in Toggle mode: distinguishes tap (dictation) from long-press (voice question to MetaChat).
    /// spec://BACKLOG#Phase6
    ///
    /// The gates decide which of the two actions may fire — the other stays
    /// dead on the same key.
    private func handleRightCmdToggleMode(isDown: Bool, gates: HotkeyGates) {
        if isDown && !rightCmdDown {
            // The switches decide on the way down: with both of Right ⌘'s
            // actions off the key is not ours in this mode either.
            guard gates.tracksRightCommand(pushToTalk: false) else { return }
            rightCmdDown = true
            rightCmdDownTime = clock()
            rightCmdHoldIsPTT = false
            otherKeysDuringRightCmd = false
            rightCmdLongPressFired = false
            // Arm long-press timer — only while the voice question is on.
            if gates.voiceQuestion {
                let holdSec = AppSettings.shared.voiceQuestionHoldMs / 1000.0
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    guard self.rightCmdDown else { return }
                    guard !self.otherKeysDuringRightCmd else { return }
                    // Re-read at fire time: a question switched off inside
                    // the hold window never starts, and the release then
                    // owes nothing.
                    guard HotkeyGates.current(AppSettings.shared).voiceQuestion else { return }
                    guard let start = self.onVoiceQuestionStart else { return }
                    self.rightCmdLongPressFired = true
                    NSLog("[HotkeyService] Right ⌘ long-press → voice question START")
                    self.deliver(start)
                }
                rightCmdLongPressTimer = work
                schedule(holdSec, work)
            }

        } else if !isDown && rightCmdDown {
            rightCmdDown = false
            rightCmdLongPressTimer?.cancel()
            rightCmdLongPressTimer = nil
            rightCmdHoldIsPTT = nil
            let started = rightCmdLongPressFired
            rightCmdLongPressFired = false
            let downTime = rightCmdDownTime
            rightCmdDownTime = nil

            if started {
                NSLog("[HotkeyService] Right ⌘ release after long-press → voice question STOP")
                deliver(onVoiceQuestionStop)
            } else if gates.transcribe,
                      let t = downTime,
                      clock().timeIntervalSince(t) < maxTapDuration,
                      !otherKeysDuringRightCmd {
                NSLog("[HotkeyService] Right ⌘ tap")
                deliver(onToggle)
            }
        }
    }

    /// Right ⌥ with long-press support: tap (<0.4s) = transcribe+translate, hold (≥2s) = translate selection.
    ///
    /// With both of its actions off the key is ignored completely.
    private func handleRightOpt(isDown: Bool) {
        let gates = HotkeyGates.current(AppSettings.shared)
        if isDown && !rightOptDown {
            // With both of Right ⌥'s actions off the key is not ours.
            guard gates.tracksRightOption else { return }
            rightOptDown = true
            rightOptDownTime = clock()
            otherKeysDuringRightOpt = false
            longPressFired = false
            // Schedule long-press timer — only while auto-translate is on.
            if gates.autoTranslate {
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    guard self.rightOptDown else { NSLog("[HotkeyService] Right ⌥ long-press cancelled: key released"); return }
                    guard !self.otherKeysDuringRightOpt else { NSLog("[HotkeyService] Right ⌥ long-press cancelled: other keys pressed"); return }
                    // Re-read at fire time: auto-translate switched off
                    // inside the window never starts.
                    guard HotkeyGates.current(AppSettings.shared).autoTranslate else { return }
                    guard let action = self.onTranslateLongPress else { return }
                    self.longPressFired = true
                    NSLog("[HotkeyService] Right ⌥ long-press detected (1.5s)")
                    self.deliver(action)
                }
                longPressTimer = work
                schedule(longPressDuration, work)
            }

        } else if !isDown && rightOptDown {
            // Always complete a hold already in flight: cancel its timer,
            // settle the state, and let the tap gate below speak.
            rightOptDown = false
            longPressTimer?.cancel()
            longPressTimer = nil
            let fired = longPressFired
            longPressFired = false
            let downTime = rightOptDownTime
            rightOptDownTime = nil

            // Fire tap only if: the translate switch is on, short press, no
            // other keys, long-press didn't fire
            if gates.translate,
               let t = downTime,
               clock().timeIntervalSince(t) < maxTapDuration,
               !otherKeysDuringRightOpt,
               !fired {
                NSLog("[HotkeyService] Right ⌥ tap detected")
                deliver(onTranslateToggle)
            }
        }
    }

    private func handleKey(
        isDown: Bool, wasDown: inout Bool, downTime: inout Date?,
        otherKeys: inout Bool, name: String, action: (() -> Void)?
    ) {
        if isDown && !wasDown {
            wasDown = true; downTime = clock(); otherKeys = false
        } else if !isDown && wasDown {
            wasDown = false
            if let t = downTime, clock().timeIntervalSince(t) < maxTapDuration && !otherKeys {
                NSLog("[HotkeyService] %@ tap detected", name)
                deliver(action)
            }
        }
    }

    /// Tear the four monitors down and put them back with the same handlers.
    ///
    /// macOS delivers global key events only to a trusted process, and these
    /// monitors do not begin working when the grant arrives later — they have
    /// to be installed again. `PermissionMonitor` calls this whenever
    /// Accessibility is granted, at any time in the session (ITER-075 step 0,
    /// US-0.3); the watch it replaces gave up after 600 s and left Right ⌘ dead
    /// until the next launch.
    func reinstallMonitors() {
        guard let onToggle, let onPTTStart, let onPTTStop, let onTranslateToggle,
              let onTranslateLongPress, let onVoiceQuestionStart, let onVoiceQuestionStop else { return }
        // Replacing observers must preserve the hold that still owns the next release.
        removeMonitors()
        register(onToggle: onToggle, onPTTStart: onPTTStart, onPTTStop: onPTTStop,
                 onTranslateToggle: onTranslateToggle, onTranslateLongPress: onTranslateLongPress,
                 onVoiceQuestionStart: onVoiceQuestionStart, onVoiceQuestionStop: onVoiceQuestionStop)
    }

    private func removeMonitors() {
        if let m = flagsMonitor { NSEvent.removeMonitor(m) }
        if let m = localFlagsMonitor { NSEvent.removeMonitor(m) }
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m) }
        flagsMonitor = nil; localFlagsMonitor = nil
        keyMonitor = nil; localKeyMonitor = nil
    }

    func unregister() {
        let pttStop = pttStarted ? onPTTStop : nil
        let voiceQuestionStop = rightCmdLongPressFired ? onVoiceQuestionStop : nil
        pttTimer?.cancel()
        pttTimer = nil
        longPressTimer?.cancel()
        longPressTimer = nil
        rightCmdLongPressTimer?.cancel()
        rightCmdLongPressTimer = nil
        rightCmdDown = false
        rightCmdDownTime = nil
        rightCmdHoldIsPTT = nil
        pttStarted = false
        rightCmdLongPressFired = false
        otherKeysDuringRightCmd = false
        rightOptDown = false
        rightOptDownTime = nil
        longPressFired = false
        otherKeysDuringRightOpt = false
        // Settle each fired hold on the same queue, before its handlers are removed.
        deliver(pttStop)
        deliver(voiceQuestionStop)
        removeMonitors()
        onToggle = nil; onPTTStart = nil; onPTTStop = nil
        onTranslateToggle = nil; onTranslateLongPress = nil
        onVoiceQuestionStart = nil; onVoiceQuestionStop = nil
    }
}
