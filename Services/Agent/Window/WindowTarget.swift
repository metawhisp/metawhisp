import AppKit
import ApplicationServices
import Carbon

/// A window by its Accessibility element, compared as the API compares elements.
struct UserWindowRef: @unchecked Sendable, Equatable {
    let element: AXUIElement
    static func == (a: UserWindowRef, b: UserWindowRef) -> Bool { CFEqual(a.element, b.element) }
}

/// The window an errand works in (ITER-084): taken by the app when the user asks — never chosen by a model — and
/// checked before every look and every act. Its app by process and launch, so a relaunched app is another; the
/// window the user was in; its document then — a page's address, else the window's title.
struct WindowTarget: Equatable, Sendable {
    let pid: pid_t
    let launched: Date?
    let bundleID: String?
    let app: String
    /// The window the user was in when they asked; nil when it could not be read, and in a test.
    var window: UserWindowRef? = nil
    /// That window's document when they asked; nil when it could not be read.
    var document: String? = nil
    /// The app exposed its menu bar and no accessibility window.
    var menuOnly = false
    var playbackChoice: PlaybackChoice? = nil
    var visiblePlayback = false

    /// The app as `pid` names it; nil when it no longer runs or is this app.
    @MainActor
    static func of(pid: pid_t) -> WindowTarget? {
        guard pid != ProcessInfo.processInfo.processIdentifier,
              let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else { return nil }
        return WindowTarget(pid: pid, launched: running.launchDate, bundleID: running.bundleIdentifier,
                            app: running.localizedName ?? running.bundleIdentifier ?? "the app")
    }

    /// Capture a verified native surface, bounded so an unresponsive app does not hold up the send.
    @MainActor
    static func captureComputer(pid: pid_t, allowingMenusOnly: Bool = true) async -> WindowTarget? {
        let driver = AXWindowDriver()
        guard driver.accessibilityTrusted, let origin = of(pid: pid),
              let bundleID = origin.bundleID, WindowInventory.mayList(bundleID: bundleID) else { return nil }
        guard let focus = await Deadline.run(within: captureLimit, { await driver.focusedComputerSurface(of: origin) })
        else { return nil }
        var target = origin
        if let window = focus {
            guard let document = await captureComputerDocument(of: window, pid: pid) else { return nil }
            target.window = window
            target.document = document
        } else {
            guard allowingMenusOnly else { return nil }
            target.menuOnly = true
            target.document = "app:" + bundleID
            let menuTarget = target
            guard await Deadline.run(within: captureLimit, { await driver.menuOnlyAvailable(menuTarget) }) == true
            else { return nil }
        }
        return target.stillRuns && !Task.isCancelled ? target : nil
    }

    private static func captureComputerDocument(of window: UserWindowRef, pid: pid_t) async -> String? {
        guard let initial = await captureDocument(of: window, allowingUntitledNative: true) else { return nil }
        if WindowReader.isWebAddress(initial) { return initial }

        let requested = await Deadline.run(within: captureLimit) {
            await Task.detached(priority: .userInitiated) {
                WindowReader.requestWebAccessibility(of: window.element, pid: pid)
            }.value
        } ?? nil
        guard let requested else { return initial }

        // Some browsers acknowledge the request immediately and materialize the page about two seconds later.
        let actual = await Deadline.run(within: .seconds(3)) { () -> String? in
            while !Task.isCancelled {
                if let page = await Task.detached(priority: .userInitiated, operation: {
                    WindowReader.webDocument(of: window.element)?.url
                }).value { return page }
                try await Task.sleep(for: .milliseconds(150))
            }
            return nil
        } ?? nil
        guard !Task.isCancelled else { return nil }
        if let actual { return actual == requested ? actual : nil }
        return initial
    }

    static let accessibilitySettingsMessage = "Grant MetaWhisp access in System Settings → Privacy & Security → Accessibility."

    static func captureDocument(of window: UserWindowRef, allowingUntitledNative: Bool = false) async -> String? {
        await Deadline.run(within: captureLimit) { () -> String? in
            await Task.detached(priority: .userInitiated) {
                if let document = WindowReader.document(of: window.element), !document.isEmpty || !allowingUntitledNative {
                    return document
                }
                if allowingUntitledNative, WindowReader.isUntitledNativeWindow(window.element) { return "" }
                return nil
            }.value
        } ?? nil
    }

    /// How long the send waits for the window and its document.
    static let captureLimit: Duration = .milliseconds(700)

    /// Whether the same app still runs: the same process, launched at the same time.
    var stillRuns: Bool {
        guard let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated else { return false }
        return running.launchDate == launched
    }

    /// What `stillRuns` is made of, for the log when an errand finds its app gone: numbers only.
    var runsDetail: String {
        let app = NSRunningApplication(processIdentifier: pid)
        return "found=\(app == nil ? 0 : 1) terminated=\(app?.isTerminated == true ? 1 : 0) "
            + "same launch=\(app?.launchDate == launched ? 1 : 0)"
    }
}

/// An explicit open uses the resolved installation and reuses an existing process when one was identified.
@MainActor
struct WindowAppOpening {
    let url: URL
    let bundleID: String
    let existing: WindowTarget?

    func open(
        _ perform: (URL, NSWorkspace.OpenConfiguration) async -> WindowTarget? = { url, configuration in
            guard let app = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration),
                  let target = WindowTarget.of(pid: app.processIdentifier), target.launched == app.launchDate,
                  target.bundleID == app.bundleIdentifier else { return nil }
            return target
        }
    ) async -> WindowTarget? {
        guard !Task.isCancelled else { return nil }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        configuration.allowsRunningApplicationSubstitution = false
        guard let app = await perform(url, configuration), !Task.isCancelled, app.bundleID == bundleID else { return nil }
        if let existing, existing.pid != app.pid || existing.launched != app.launched { return nil }
        return app
    }
}

/// The native destination, bound to a process launch and a window reference.
struct WindowSurface: Equatable, Sendable {
    let pid: pid_t
    let launched: Date?
    let window: UserWindowRef?
    let app: String
    var menuOnly = false

    func matchesForWindowSwitch(focused: @autoclosure () -> UserWindowRef?,
                                confirmsMenuOnly: @autoclosure () -> Bool) -> Bool {
        if menuOnly { return window == nil && confirmsMenuOnly() }
        guard let window else { return false }
        return focused() == window
    }
}

/// The generation of a native observation; its control indexes are valid only for this look.
struct WindowObservation: Equatable, Sendable {
    let surface: WindowSurface
    let generation = UUID()
}

struct WindowDestination: Sendable {
    let record: WindowInventory.Record
    let target: WindowTarget
    var preview: WindowPreview? = nil
}

struct WindowPreview: Equatable, Sendable {
    let window: UserWindowRef
    let webArea: UserWindowRef
    let document: String
    let title: String
    let labels: [String]
}

struct WindowPlaybackGroups: Sendable {
    private(set) var references: [UserWindowRef] = []
    private(set) var region: UserWindowRef?

    static func isRegion(role: String, subrole: String?) -> Bool {
        role == "AXLandmarkRegion" || (role == kAXGroupRole && subrole == "AXLandmarkRegion")
    }

    mutating func append(_ reference: UserWindowRef, role: String, subrole: String? = nil) {
        guard role == kAXGroupRole || role == "AXLandmarkRegion" else { return }
        references.append(reference)
        if region == nil, Self.isRegion(role: role, subrole: subrole) { region = reference }
    }
}

struct WindowPlaybackSample: Sendable {
    struct Context: Equatable, Sendable {
        let webArea: UserWindowRef
        let address: String
        let region: UserWindowRef?
    }

    let timeline: UserWindowRef
    let group: UserWindowRef
    let range: ClosedRange<Double>?
    let position: Double
    let context: Context

    func isSamePlayer(as previous: WindowPlaybackSample) -> Bool {
        timeline == previous.timeline && group == previous.group && range == previous.range && context == previous.context
    }

    static func playerGroup(control: WindowPlaybackGroups, timeline: WindowPlaybackGroups) -> UserWindowRef? {
        guard control.region == timeline.region,
              let group = timeline.references.first(where: { control.references.contains($0) }),
              group == control.references.first || group == timeline.references.first else { return nil }
        return group
    }
}

struct WindowPlaybackReading: Sendable {
    let bounds: ClosedRange<Double>?
    let position: Double

    /// Elapsed time shown on a player, with an optional total duration.
    static func clock(_ label: String) -> WindowPlaybackReading? {
        let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count == 2, let current = timeCode(String(parts[0])), let total = timeCode(String(parts[1])),
           total > 0, current <= total {
            return WindowPlaybackReading(bounds: 0...total, position: current)
        }
        guard parts.count == 1 else { return nil }
        if let time = timeCode(text) { return WindowPlaybackReading(bounds: nil, position: time) }
        guard let seconds = text.split(whereSeparator: \.isWhitespace).last, seconds.last == "s",
              let value = Double(seconds.dropLast().replacingOccurrences(of: ",", with: ".")),
              value.isFinite, value >= 0 else { return nil }
        return WindowPlaybackReading(bounds: nil, position: value)
    }

    /// AXSlider may report aria-valuetext such as "elapsed time: 0:20" in place of a numerical range.
    static func sliderClock(_ text: String) -> WindowPlaybackReading? {
        if let position = timeCode(text) { return WindowPlaybackReading(bounds: nil, position: position) }
        let parts = text.components(separatedBy: ": ")
        guard parts.count == 2, parts[0].contains(where: \.isLetter), !parts[0].contains(where: \.isNumber),
              let position = timeCode(parts[1]) else { return nil }
        return WindowPlaybackReading(bounds: nil, position: position)
    }

    private static func timeCode(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), parts.last?.count == 2 else { return nil }
        var seconds = 0
        for (index, part) in parts.enumerated() {
            let digits = part.compactMap(\.wholeNumberValue)
            guard !part.isEmpty, part.count <= 4, digits.count == part.count, digits.allSatisfy({ (0...9).contains($0) })
            else { return nil }
            let number = digits.reduce(0) { $0 * 10 + $1 }
            guard index == 0 || number < 60 else { return nil }
            seconds = seconds * 60 + number
        }
        return Double(seconds)
    }
}

struct WindowPressOrigin: Sendable {
    let target: WindowTarget
    let surface: WindowSurface
    let startedAt: TimeInterval
    var pointerWindow: WindowInventory.Record? = nil
    var pointerAddress: String? = nil
    var visualWebArea: UserWindowRef? = nil
    var visualPoint: CGPoint? = nil
    /// The commits the user's words opened for this act (TASK-3.3): none unless the errand's authority names one.
    var commits: Set<WindowCommit> = []
}

/// An app open on the computer, as the user's words are matched to it (TASK-3.3).
struct WindowOpenApp: Equatable, Sendable {
    let name: String
    let pid: pid_t
}

/// How a paste went (review: what was sent is never mistaken for what was not).
enum PasteOutcome: Equatable {
    /// Nothing was sent: the app was not in front, the field did not take the focus, the clipboard was not ours.
    case notSent
    /// The field no longer held what was read right before the paste: nothing was sent.
    case changed
    /// ⌘V was sent; whether the field changed after it within the wait.
    case sent(landed: Bool)
}

/// How a press went.
enum PressOutcome: Equatable, Sendable {
    case pressed(transition: WindowTarget? = nil, direct: Bool = false)
    case notPressed(String)
    case unconfirmedAfterPress
}

/// The hands and eyes on the user's window, one seam (ITER-084): the app's are the Accessibility API and the
/// system's own input events; a test's keep what is asked of them.
@MainActor
protocol WindowDriver: WindowTypingHands {
    var accessibilityTrusted: Bool { get }
    /// The target's window now, read — the window the user asked in, or the one the errand's own act opened.
    func look(_ target: WindowTarget, window: UserWindowRef?) async -> WindowLook?
    /// The app's focused window now.
    func focusedWindow(of target: WindowTarget) async -> UserWindowRef?
    /// The computer's active window or its attached sheet, with protected dialogs excluded.
    func focusedComputerSurface(of target: WindowTarget) async -> UserWindowRef?
    func menuOnlyAvailable(_ target: WindowTarget) async -> Bool
    /// The app's windows now: what a window the errand's own act opens is told apart by.
    func windows(of target: WindowTarget) async -> [UserWindowRef]
    /// Whether the window is no more, on its own answer: a list that could not be read proves nothing.
    func windowClosed(_ window: UserWindowRef, of target: WindowTarget) async -> Bool
    /// A window's document now: a page's address, else its title.
    func document(of window: UserWindowRef?, in target: WindowTarget) async -> String?
    func confirmsWriteDocument(_ expected: String, in window: UserWindowRef, of target: WindowTarget) async -> Bool
    /// Whether the target's app still runs — the same process, launched at the same time.
    func runs(_ target: WindowTarget) -> Bool
    /// The process of the app in front.
    func frontmost() -> pid_t?
    func appName(of pid: pid_t) -> String?
    /// The apps open now that the computer may work in: what a quit or a close the user asked for is bound to.
    func openApps() -> [WindowOpenApp]
    func bringForward(_ pid: pid_t) async -> Bool
    func userInteracted(since start: TimeInterval) -> Bool
    func openApp(named name: String, from target: WindowTarget, startedAt: TimeInterval) async -> WindowTarget?
    /// Whether the app of that name is one the computer never works in (`WindowInventory`): asked before it is opened.
    func protects(appNamed name: String) -> Bool
    func previewWindow(_ destination: WindowDestination) async -> WindowPreview?
    func matchesPreview(_ preview: WindowPreview) async -> Bool
    func playbackSample(_ timeline: WindowHandle, control: WindowHandle, in target: WindowTarget,
                        matching group: UserWindowRef?, within region: UserWindowRef?) async -> WindowPlaybackSample?
    /// What the screen shows of the player: the control the brain named, the same control again, or the labels
    /// on its unnamed buttons for the brain to choose from.
    func visualPlayback(from origin: WindowPressOrigin, buttons: [WindowHandle], timelines: [WindowHandle],
                        find: WindowVisualPlayback.Find) async -> WindowVisualSight?
    func focusWindow(_ destination: WindowDestination, from source: WindowSurface,
                     startedAt: TimeInterval) async -> WindowTarget?
    /// Whether this live control still matches what the model was shown.
    func matchesIdentity(_ handle: WindowHandle) async -> Bool
    /// Presses a control: its own press when it names one, else a click where it is shown — only when that very
    /// control is what is under the point.
    func press(_ handle: WindowHandle, of pid: pid_t, following origin: WindowPressOrigin?) async -> PressOutcome
    func pressKey(_ key: WindowKeyStroke, in target: WindowTarget, on page: ObservedPage,
                  startedAt: TimeInterval) async -> PressOutcome
    func chooseMenu(_ path: WindowMenuPath, from origin: WindowPressOrigin) async -> PressOutcome
    func resolveMenuShortcut(_ key: WindowKeyStroke, from origin: WindowPressOrigin) async -> WindowMenuPath?
    /// Return in the field — only while it has the focus.
    func pressReturn(in handle: WindowHandle, expecting text: String, of pid: pid_t) async -> Bool
    func scroll(down: Bool, pages: Double, in pid: pid_t) async
}

extension WindowDriver {
    func protects(appNamed name: String) -> Bool { false }
    func windowClosed(_ window: UserWindowRef, of target: WindowTarget) async -> Bool { false }
    func openApps() -> [WindowOpenApp] { [] }
    func confirmsWriteDocument(_ expected: String, in window: UserWindowRef, of target: WindowTarget) async -> Bool {
        await document(of: window, in: target) == expected
    }
    func previewWindow(_ destination: WindowDestination) async -> WindowPreview? { nil }
    func matchesPreview(_ preview: WindowPreview) async -> Bool { false }
    func playbackSample(_ timeline: WindowHandle, control: WindowHandle, in target: WindowTarget,
                        matching group: UserWindowRef?, within region: UserWindowRef?) async -> WindowPlaybackSample? { nil }
    func visualPlayback(from origin: WindowPressOrigin, buttons: [WindowHandle], timelines: [WindowHandle],
                        find: WindowVisualPlayback.Find) async -> WindowVisualSight? { nil }
}

/// The app's driver: the Accessibility API, off the main thread, and the system's input events for what the API
/// cannot do — a click where a control is shown, ⌘V, Return, the wheel. Each effect is checked right before it is
/// sent: the app in front, the element focused or under the point, the field's text as read, no Stop.
@MainActor
final class AXWindowDriver: WindowDriver {
    var accessibilityTrusted: Bool { AXIsProcessTrusted() }

    func look(_ target: WindowTarget, window: UserWindowRef?) async -> WindowLook? {
        let pid = target.pid, bundle = target.bundleID, element = window?.element
        if target.menuOnly {
            guard window == nil, await menuOnlyAvailable(target) else { return nil }
        }
        var apps: [pid_t: WindowTarget] = [:]
        for app in NSWorkspace.shared.runningApplications
            where !app.isTerminated && (app.activationPolicy == .regular || app.processIdentifier == pid) {
            guard app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
                  WindowInventory.mayList(bundleID: app.bundleIdentifier) else { continue }
            apps[app.processIdentifier] = WindowTarget(pid: app.processIdentifier, launched: app.launchDate,
                bundleID: app.bundleIdentifier, app: app.localizedName ?? app.bundleIdentifier ?? "the app")
        }
        let appNames = apps
        return await Task.detached(priority: .userInitiated) { () -> WindowLook? in
            let window: AXUIElement?
            let look: WindowLook
            if target.menuOnly {
                window = nil
                let page = ObservedPage(url: "app:" + (bundle ?? "unknown"), title: target.app, truncated: false,
                                        flags: .none, elements: [])
                look = WindowLook(page: page, handles: [:], fullText: "")
            } else {
                guard let observed = element ?? WindowReader.window(of: pid) else { return nil }
                var role: CFTypeRef?
                // A closed window answers no role: it shows nothing any more.
                guard AXUIElementCopyAttributeValue(observed, kAXRoleAttribute as CFString, &role) == .success else { return nil }
                window = observed
                look = WindowEyes.look(window: WindowReader.read(observed), bundleID: bundle)
            }
            guard WindowInventory.mayList(bundleID: bundle) else { return look }
            var page = look.page
            var destinations: [Int: WindowDestination] = [:]
            page.menus = WindowReader.menuTitles(of: pid)
            if let desktop = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] {
                let bounds = window.flatMap { window -> CGRect? in
                    let app = AXUIElementCreateApplication(pid)
                    guard AXUIElementSetMessagingTimeout(app, HereEyes.messagingTimeout) == .success,
                          let focus = WindowReader.element(app, kAXFocusedWindowAttribute), CFEqual(focus, window)
                    else { return nil }
                    return WindowReader.bounds(of: focus)
                }
                let isFront = await MainActor.run { self.frontmost() == pid }
                let focused = isFront ? bounds.map { (pid, $0, page.title) } : nil
                let entries = WindowInventory.entries(in: desktop, apps: appNames.mapValues(\.app), focused: focused,
                                                      displays: WindowInventory.activeDisplays())
                page.windows = entries.map(\.display)
                destinations = Dictionary(grouping: entries, by: \.record.id).compactMapValues { matches in
                    guard matches.count == 1, let record = matches.first?.record,
                          let app = appNames[record.pid] else { return nil }
                    return WindowDestination(record: record, target: app)
                }
            }
            return WindowLook(page: page, handles: look.handles, fullText: look.fullText, desktopWindows: destinations,
                              hasWebArea: look.hasWebArea)
        }.value
    }

    func focusedWindow(of target: WindowTarget) async -> UserWindowRef? {
        let pid = target.pid
        return await Task.detached(priority: .userInitiated) { WindowReader.window(of: pid).map(UserWindowRef.init) }.value
    }

    func focusedComputerSurface(of target: WindowTarget) async -> UserWindowRef? {
        let pid = target.pid
        return await Task.detached(priority: .userInitiated) { Self.computerFocus(pid)?.surface }.value
    }

    func menuOnlyAvailable(_ target: WindowTarget) async -> Bool {
        guard target.menuOnly, target.window == nil, accessibilityTrusted, target.stillRuns,
              WindowInventory.mayList(bundleID: target.bundleID) else { return false }
        let pid = target.pid
        let confirmed = await Task.detached(priority: .userInitiated) {
            Self.hasNoAXWindow(pid) && !WindowReader.menuTitles(of: pid).isEmpty
        }.value
        return confirmed && target.stillRuns && !Task.isCancelled
    }

    private nonisolated static func hasNoAXWindow(_ pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        guard !IsSecureEventInputEnabled(), WindowReader.safeComputerElement(app, ownedBy: pid) else { return false }
        var focused: CFTypeRef?
        var focusedTopLevel: AXError?
        switch AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) {
        case .success:
            guard let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
            let element = focused as! AXUIElement
            guard WindowReader.safeComputerElement(element, ownedBy: pid),
                  let role = WindowReader.string(element, kAXRoleAttribute),
                  ![kAXWindowRole, kAXSheetRole, kAXDrawerRole, "AXDialog"].contains(role) else { return false }
            var topLevel: CFTypeRef?
            focusedTopLevel = AXUIElementCopyAttributeValue(element, kAXTopLevelUIElementAttribute as CFString, &topLevel)
        case .noValue, .attributeUnsupported:
            break
        default:
            return false
        }
        var ignoredWindow: CFTypeRef?
        let focusedWindow = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &ignoredWindow)
        let mainWindow = AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &ignoredWindow)
        var windows: CFTypeRef?
        let listed = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
        return WindowMenuOnlyScope.confirmsNoWindow(
            focused: focusedWindow, main: mainWindow, listed: listed,
            listIsEmpty: (windows as? [AXUIElement])?.isEmpty == true, focusedTopLevel: focusedTopLevel
        )
    }

    func windows(of target: WindowTarget) async -> [UserWindowRef] {
        let pid = target.pid
        return await Task.detached(priority: .userInitiated) {
            WindowReader.elements(AXUIElementCreateApplication(pid), kAXWindowsAttribute).map(UserWindowRef.init)
        }.value
    }

    func windowClosed(_ window: UserWindowRef, of target: WindowTarget) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            var role: CFTypeRef?
            _ = AXUIElementSetMessagingTimeout(window.element, WindowReader.keyMessagingTimeout)
            return AXUIElementCopyAttributeValue(window.element, kAXRoleAttribute as CFString, &role) == .invalidUIElement
        }.value
    }

    func document(of window: UserWindowRef?, in target: WindowTarget) async -> String? {
        guard let element = window?.element else { return nil }
        return await Task.detached(priority: .userInitiated) { WindowReader.document(of: element) }.value
    }

    func confirmsWriteDocument(_ expected: String, in window: UserWindowRef, of target: WindowTarget) async -> Bool {
        if expected.isEmpty {
            return await WindowTarget.captureDocument(of: window, allowingUntitledNative: true) == expected
        }
        return await document(of: window, in: target) == expected
    }

    func runs(_ target: WindowTarget) -> Bool { target.stillRuns }

    func frontmost() -> pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }

    func appName(of pid: pid_t) -> String? { WindowTarget.of(pid: pid)?.app }

    func openApps() -> [WindowOpenApp] {
        NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated
                && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
                && WindowInventory.mayList(bundleID: $0.bundleIdentifier)
        }.compactMap { app in app.localizedName.map { WindowOpenApp(name: $0, pid: app.processIdentifier) } }
    }

    func bringForward(_ pid: pid_t) async -> Bool {
        guard !Task.isCancelled, !IsSecureEventInputEnabled(),
              let app = NSRunningApplication(processIdentifier: pid), app.activate(options: []) else { return false }
        for _ in 0..<50 {
            if frontmost() == pid { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return frontmost() == pid
    }

    func userInteracted(since start: TimeInterval) -> Bool {
        Self.hardwareInput(since: start)
    }

    private nonisolated static func hardwareInput(since start: TimeInterval) -> Bool {
        let events: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp, .rightMouseDown,
                                     .rightMouseUp, .otherMouseDown, .otherMouseUp, .mouseMoved, .leftMouseDragged,
                                     .rightMouseDragged, .otherMouseDragged, .scrollWheel]
        let age = events.map { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) }.min() ?? 0
        return !age.isFinite || age <= ProcessInfo.processInfo.systemUptime - start
    }

    func protects(appNamed name: String) -> Bool {
        let requested = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requested.isEmpty, requested.count <= 120, !requested.contains("/"), !requested.contains("\\") else { return false }
        // The app as `openApp` would find it: one that runs under that name, else the one installed under it.
        let running = NSWorkspace.shared.runningApplications.filter { app in
            [app.localizedName, app.bundleIdentifier].compactMap { $0 }.contains {
                $0.localizedCaseInsensitiveCompare(requested) == .orderedSame
            }
        }.compactMap(\.bundleIdentifier)
        let installed = appURL(named: requested).flatMap { Bundle(url: $0)?.bundleIdentifier }
        return (running + [installed].compactMap { $0 }).contains { !WindowInventory.mayList(bundleID: $0) }
    }

    func openApp(named name: String, from target: WindowTarget, startedAt: TimeInterval) async -> WindowTarget? {
        let requested = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requested.isEmpty, requested.count <= 120, !requested.contains("/"), !requested.contains("\\"),
              !Task.isCancelled, frontmost() == target.pid, !userInteracted(since: startedAt) else { return nil }
        let running = NSWorkspace.shared.runningApplications.filter { app in
            app.activationPolicy == .regular && !app.isTerminated
                && [app.localizedName, app.bundleIdentifier].compactMap { $0 }.contains {
                    $0.localizedCaseInsensitiveCompare(requested) == .orderedSame
                }
        }
        guard running.count <= 1 else { return nil }
        let existing: WindowTarget?
        let appURL: URL?
        if let app = running.first {
            guard let target = WindowTarget.of(pid: app.processIdentifier), target.launched == app.launchDate,
                  target.bundleID == app.bundleIdentifier, let url = app.bundleURL else { return nil }
            existing = target
            appURL = url
        } else {
            existing = nil
            appURL = self.appURL(named: requested)
        }
        guard let url = appURL, let bundle = Bundle(url: url)?.bundleIdentifier,
              WindowInventory.mayList(bundleID: bundle), bundle != Bundle.main.bundleIdentifier,
              existing.map({ $0.bundleID == bundle && $0.stillRuns }) ?? true,
              !Task.isCancelled, frontmost() == target.pid, !userInteracted(since: startedAt),
              let destination = await WindowAppOpening(url: url, bundleID: bundle, existing: existing).open()
        else { return nil }

        // LaunchServices can return before the app's foreground window is ready.
        let deadline = ContinuousClock.now + .seconds(3)
        for _ in 0..<12 {
            let front = frontmost()
            guard !Task.isCancelled, front == target.pid || front == destination.pid,
                  !userInteracted(since: startedAt), destination.stillRuns else { return nil }
            if ContinuousClock.now >= deadline { break }
            if front == destination.pid,
               let opened = await WindowTarget.captureComputer(pid: destination.pid, allowingMenusOnly: false),
               opened.launched == destination.launched, opened.bundleID == destination.bundleID,
               ContinuousClock.now < deadline, frontmost() == destination.pid,
               !Task.isCancelled, !userInteracted(since: startedAt) {
                return opened
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        var menuTarget = destination
        menuTarget.menuOnly = true
        menuTarget.document = "app:" + bundle
        guard !Task.isCancelled, frontmost() == destination.pid, !userInteracted(since: startedAt),
              await menuOnlyAvailable(menuTarget), frontmost() == destination.pid, !Task.isCancelled,
              !userInteracted(since: startedAt) else { return nil }
        return menuTarget
    }

    private func appURL(named name: String) -> URL? {
        if let registered = NSWorkspace.shared.urlForApplication(withBundleIdentifier: name) { return registered }
        let domains: FileManager.SearchPathDomainMask = [.systemDomainMask, .localDomainMask, .userDomainMask]
        let roots = FileManager.default.urls(for: .applicationDirectory, in: domains)
        let directories = roots.flatMap { [$0, $0.appendingPathComponent("Utilities", isDirectory: true)] }
        let apps = directories.flatMap {
            (try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil,
                                                         options: .skipsHiddenFiles)) ?? []
        }
        let matches = Set(apps.filter { url in
            guard url.pathExtension.lowercased() == "app", let bundle = Bundle(url: url) else { return false }
            let names = [url.deletingPathExtension().lastPathComponent,
                         bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String,
                         bundle.object(forInfoDictionaryKey: "CFBundleName") as? String]
            return names.compactMap { $0 }.contains { $0.localizedCaseInsensitiveCompare(name) == .orderedSame }
        }.map { $0.resolvingSymlinksInPath() })
        return matches.count == 1 ? matches.first : nil
    }

    func previewWindow(_ destination: WindowDestination) async -> WindowPreview? {
        let target = destination.target, record = destination.record
        guard target.pid == record.pid, target.stillRuns, WindowInventory.mayList(bundleID: target.bundleID),
              !Task.isCancelled, !IsSecureEventInputEnabled() else { return nil }
        let result = await Deadline.run(within: .seconds(4)) {
            await Task.detached(priority: .userInitiated) { () -> WindowPreview? in
                let deadline = ContinuousClock.now + WindowTarget.captureLimit
                let labelDeadline = ContinuousClock.now + .seconds(4)
                let app = AXUIElementCreateApplication(target.pid)
                guard Self.recordIsCurrent(record, requiringOnScreen: true),
                      AXUIElementSetMessagingTimeout(app, WindowReader.keyMessagingTimeout) == .success else { return nil }
                AccessibilityAccess.requestManual(on: app)
                guard let window = WindowReader.matchingWindow(record, in: app, until: deadline),
                      !IsSecureEventInputEnabled() else { return nil }
                let tree = WindowReader.read(window.element, includeValue: false)
                guard let page = WindowEyes.page(in: tree), let document = page.url, !document.isEmpty,
                      let scheme = URL(string: document)?.scheme?.lowercased(), ["https", "http", "file"].contains(scheme),
                      let pageElement = page.element, let pageBounds = WindowReader.bounds(of: pageElement),
                      let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow, .excludeDesktopElements],
                                                           CGWindowID(record.id)) as? [[String: Any]],
                      Self.recordIsCurrent(record, requiringOnScreen: true) else { return nil }
                let viewport = pageBounds.intersection(record.bounds)
                let covering = WindowInventory.coveringBounds(in: above)
                let labels = WindowEyes.webControlLabels(in: page) { node in
                    guard ContinuousClock.now < labelDeadline, let element = node.element,
                          AXUIElementSetMessagingTimeout(element, WindowReader.keyMessagingTimeout) == .success,
                          let bounds = WindowReader.bounds(of: element) else { return false }
                    let center = CGPoint(x: bounds.midX, y: bounds.midY)
                    return viewport.contains(center) && !covering.contains(where: { $0.contains(center) })
                }
                guard Self.recordIsCurrent(record, requiringOnScreen: true) else { return nil }
                return WindowPreview(window: window, webArea: UserWindowRef(element: pageElement),
                                     document: document, title: tree.title ?? record.title, labels: labels)
            }.value
        } ?? nil
        guard let result, target.stillRuns, !Task.isCancelled, !IsSecureEventInputEnabled(),
              await matchesPreview(result) else { return nil }
        return result
    }

    func matchesPreview(_ preview: WindowPreview) async -> Bool {
        guard !Task.isCancelled, !IsSecureEventInputEnabled() else { return false }
        return await Deadline.run(within: WindowTarget.captureLimit) {
            await Task.detached(priority: .userInitiated) {
                guard let page = WindowReader.webDocument(of: preview.window.element) else { return false }
                return page.url == preview.document && UserWindowRef(element: page.element) == preview.webArea
            }.value
        } == true && !Task.isCancelled && !IsSecureEventInputEnabled()
    }

    func playbackSample(_ timeline: WindowHandle, control: WindowHandle, in target: WindowTarget,
                        matching group: UserWindowRef?, within region: UserWindowRef?) async -> WindowPlaybackSample? {
        guard let window = target.window, let clock = timeline.element, let button = control.element,
              target.stillRuns, frontmost() == target.pid, !Task.isCancelled, !IsSecureEventInputEnabled() else { return nil }
        return await Deadline.run(within: WindowTarget.captureLimit) {
            await Task.detached(priority: .userInitiated) { () -> WindowPlaybackSample? in
                let pid = target.pid
                guard Self.exactFocus(pid) == window, !IsSecureEventInputEnabled(),
                      let document = WindowReader.webDocument(of: window.element),
                      let frame = WindowReader.bounds(of: document.element) else { return nil }
                if let region {
                    return Self.regionClock(clock, control: button, anchor: group, region: region,
                                            document: document, viewport: frame, pid: pid)
                }
                guard let groups = WindowReader.webGroups(above: clock, in: document.element, pid: pid),
                      let role = WindowReader.string(clock, kAXRoleAttribute),
                      let bounds = WindowReader.bounds(of: clock), frame.contains(CGPoint(x: bounds.midX, y: bounds.midY))
                else { return nil }
                let scope: UserWindowRef?
                if let group {
                    guard groups.references.contains(group) else { return nil }
                    // Play may be replaced by Pause. If Play still resolves, it must stay with its selected timer.
                    if let buttonGroups = WindowReader.webGroups(above: button, in: document.element, pid: pid),
                       buttonGroups.region != groups.region || !buttonGroups.references.contains(group) { return nil }
                    scope = group
                } else {
                    guard let buttonGroups = WindowReader.webGroups(above: button, in: document.element, pid: pid),
                          let buttonBounds = WindowReader.bounds(of: button),
                          frame.contains(CGPoint(x: buttonBounds.midX, y: buttonBounds.midY)) else { return nil }
                    scope = WindowPlaybackSample.playerGroup(control: buttonGroups, timeline: groups)
                }
                let value: WindowPlaybackReading?
                switch role {
                case "AXSlider": value = WindowReader.sliderRange(of: clock)
                case "AXStaticText":
                    let text = WindowReader.string(clock, kAXValueAttribute) ?? WindowReader.string(clock, kAXTitleAttribute)
                    value = text.flatMap(WindowPlaybackReading.clock)
                default: value = nil
                }
                guard let scope, let value else { return nil }
                let context = WindowPlaybackSample.Context(webArea: UserWindowRef(element: document.element),
                                                           address: document.url, region: groups.region)
                return WindowPlaybackSample(timeline: UserWindowRef(element: clock), group: scope, range: value.bounds,
                                            position: value.position, context: context)
            }.value
        } ?? nil
    }

    // A renderer can replace the text node at each update. Bind its one-child container, not the text leaf.
    private nonisolated static func regionClock(_ observed: AXUIElement, control: AXUIElement, anchor: UserWindowRef?,
                                               region: UserWindowRef, document: (url: String, element: AXUIElement),
                                               viewport: CGRect, pid: pid_t) -> WindowPlaybackSample? {
        guard let container = anchor?.element ?? WindowReader.element(observed, kAXParentAttribute),
              !CFEqual(container, region.element), WindowReader.string(container, kAXRoleAttribute) == "AXGroup",
              let groups = WindowReader.webGroups(above: container, in: document.element, pid: pid),
              groups.region == region else { return nil }
        if let controlGroups = WindowReader.webGroups(above: control, in: document.element, pid: pid) {
            guard controlGroups.region == region else { return nil }
        } else if anchor == nil {
            return nil
        }
        let children = WindowReader.elements(container, kAXChildrenAttribute)
        guard children.count == 1, let text = children.first, anchor != nil || CFEqual(text, observed),
              WindowReader.safeComputerElement(text, ownedBy: pid),
              WindowReader.string(text, kAXRoleAttribute) == "AXStaticText",
              let bounds = WindowReader.bounds(of: text), viewport.contains(CGPoint(x: bounds.midX, y: bounds.midY)),
              let words = WindowReader.string(text, kAXValueAttribute) ?? WindowReader.string(text, kAXTitleAttribute),
              let reading = WindowPlaybackReading.clock(words) else { return nil }
        let reference = UserWindowRef(element: container)
        let context = WindowPlaybackSample.Context(webArea: UserWindowRef(element: document.element),
                                                   address: document.url, region: region)
        return WindowPlaybackSample(timeline: reference, group: reference, range: reading.bounds,
                                    position: reading.position, context: context)
    }

    func visualPlayback(from origin: WindowPressOrigin, buttons: [WindowHandle], timelines: [WindowHandle],
                        find: WindowVisualPlayback.Find) async -> WindowVisualSight? {
        guard let record = origin.pointerWindow, let address = origin.pointerAddress,
              let scheme = URL(string: address)?.scheme?.lowercased(), ["https", "http", "file"].contains(scheme),
              let window = origin.surface.window, let screen = AppDelegate.shared?.screenContext else { return nil }
        var target = origin.target
        target.window = window
        target.document = address
        let capturedTarget = target
        guard !buttons.isEmpty, !timelines.isEmpty, !Task.isCancelled, Self.ownsMenuApp(origin),
              let webArea = await Deadline.run(within: WindowTarget.captureLimit, {
                  await Task.detached { () -> UserWindowRef? in
                      guard let page = WindowReader.webDocument(of: window.element), page.url == address else { return nil }
                      return UserWindowRef(element: page.element)
                  }.value
              }) ?? nil, origin.visualWebArea.map({ $0 == webArea }) ?? true,
              let blocks = await Deadline.run(within: .seconds(2), {
                  await screen.readSelectedPlaybackWindow(capturedTarget, expected: record)
              }) ?? nil, Self.ownsMenuApp(origin)
        else { return nil }
        return await Deadline.run(within: WindowTarget.captureLimit) {
            await Task.detached(priority: .userInitiated) { () -> WindowVisualSight? in
                let pid = capturedTarget.pid
                guard Self.ownsMenuApp(origin), Self.exactFocus(pid) == window,
                      Self.recordIsCurrent(record, requiringOnScreen: true),
                      let page = WindowReader.webDocument(of: window.element), page.url == address,
                      UserWindowRef(element: page.element) == webArea,
                      let viewport = WindowReader.bounds(of: page.element)
                else { return nil }
                func matches(_ handle: WindowHandle, at point: CGPoint, roles: Set<String>) -> Bool {
                    guard let element = handle.element, let role = WindowReader.string(element, kAXRoleAttribute),
                          roles.contains(role), Self.isUnder(point, element: element, pid: pid) else { return false }
                    return (WindowReader.attribute(element, kAXEnabledAttribute) as? Bool) != false
                }
                let player: WindowVisualPlayback
                switch find {
                case .labels:
                    // Only a text on exactly one of the window's unnamed buttons is offered to the brain.
                    let listed = WindowVisualPlayback.candidates(blocks, window: record.bounds, viewport: viewport).filter { found in
                        let point = CGPoint(x: found.control.midX, y: found.control.midY)
                        return buttons.filter { matches($0, at: point, roles: ["AXButton"]) }.count == 1
                    }
                    guard Self.exactFocus(pid) == window, Self.ownsMenuApp(origin),
                          ScreenContextService.permitsVisualPlayback(in: capturedTarget) else { return nil }
                    return .labels(listed)
                case .named(let label):
                    guard let read = WindowVisualPlayback.read(blocks, window: record.bounds, viewport: viewport, named: label)
                    else { return nil }
                    player = read
                case .sameControl(let earlier):
                    guard let read = WindowVisualPlayback.read(blocks, window: record.bounds, viewport: viewport, at: earlier)
                    else { return nil }
                    player = read
                }
                let buttonPoint = CGPoint(x: player.control.midX, y: player.control.midY)
                let clockPoint = CGPoint(x: player.timeline.midX, y: player.timeline.midY)
                let foundButtons = buttons.filter { matches($0, at: buttonPoint, roles: ["AXButton"]) }
                let foundTimelines = timelines.filter { matches($0, at: clockPoint, roles: ["AXSlider", "AXStaticText"]) }
                guard foundButtons.count == 1, let button = foundButtons.first, let buttonElement = button.element,
                      foundTimelines.count == 1, let timeline = foundTimelines.first, let timelineElement = timeline.element,
                      let buttonGroups = WindowReader.webGroups(above: buttonElement, in: webArea.element, pid: pid),
                      let timerGroups = WindowReader.webGroups(above: timelineElement, in: webArea.element, pid: pid),
                      WindowPlaybackSample.playerGroup(control: buttonGroups, timeline: timerGroups) != nil,
                      Self.exactFocus(pid) == window, Self.ownsMenuApp(origin),
                      ScreenContextService.permitsVisualPlayback(in: capturedTarget) else { return nil }
                return .controls(WindowVisualControls(player: player, webArea: webArea, button: button.id, timeline: timeline.id))
            }.value
        } ?? nil
    }

    func focusWindow(_ destination: WindowDestination, from source: WindowSurface,
                     startedAt: TimeInterval) async -> WindowTarget? {
        let target = destination.target
        let record = destination.record, preview = destination.preview
        guard target.pid == record.pid, target.stillRuns, WindowInventory.mayList(bundleID: target.bundleID),
              let origin = WindowTarget.of(pid: source.pid), origin.launched == source.launched,
              source.menuOnly == (source.window == nil), frontmost() == source.pid, !Task.isCancelled,
              !userInteracted(since: startedAt), !IsSecureEventInputEnabled() else { return nil }
        let possible = await Deadline.run(within: WindowTarget.captureLimit) {
            await Task.detached(priority: .userInitiated) { () -> UserWindowRef? in
                let deadline = ContinuousClock.now + WindowTarget.captureLimit
                let app = AXUIElementCreateApplication(target.pid)
                guard Self.recordIsCurrent(record, requiringOnScreen: preview != nil),
                      source.matchesForWindowSwitch(focused: Self.exactFocus(source.pid),
                                                    confirmsMenuOnly: Self.hasNoAXWindow(source.pid)),
                      AXUIElementSetMessagingTimeout(app, WindowReader.keyMessagingTimeout) == .success else { return nil }
                return WindowReader.matchingWindow(record, in: app, until: deadline)
            }.value
        }
        guard let window = possible ?? nil else { return nil }
        if let preview {
            guard window == preview.window, await matchesPreview(preview) else { return nil }
        }
        if source.menuOnly {
            let stillMenuOnly = await Deadline.run(within: WindowTarget.captureLimit) {
                await Task.detached(priority: .userInitiated) { Self.hasNoAXWindow(source.pid) }.value
            }
            guard stillMenuOnly == true else { return nil }
        }
        guard frontmost() == source.pid, target.stillRuns, origin.stillRuns,
              !Task.isCancelled, !userInteracted(since: startedAt), !IsSecureEventInputEnabled() else { return nil }
        if source.pid != target.pid, !(await bringForward(target.pid)) { return nil }

        let raised = await withTaskGroup(of: Bool.self) { group in
            group.addTask(priority: .userInitiated) {
                func safe() -> Bool {
                    !Task.isCancelled && NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid
                        && target.stillRuns && !Self.hardwareInput(since: startedAt) && !IsSecureEventInputEnabled()
                }
                guard safe(), Self.recordIsCurrent(record, requiringOnScreen: preview != nil),
                      WindowReader.bounds(of: window.element) == record.bounds,
                      WindowReader.ordinaryWindow(window.element), safe() else { return false }
                if Self.exactFocus(target.pid) == window { return true }
                if (WindowReader.attribute(window.element, kAXMinimizedAttribute) as? NSNumber)?.boolValue == true {
                    guard safe(), AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString,
                                                               kCFBooleanFalse) == .success else { return false }
                }
                guard safe() else { return false }
                return AXUIElementPerformAction(window.element, kAXRaiseAction as CFString) == .success
            }
            return await group.next() ?? false
        }
        guard raised else { return nil }
        let deadline = ContinuousClock.now + .seconds(3)
        for _ in 0..<12 {
            guard ContinuousClock.now < deadline, !Task.isCancelled, target.stillRuns,
                  frontmost() == target.pid, !userInteracted(since: startedAt) else { return nil }
            let focused = await Task.detached(priority: .userInitiated) { Self.exactFocus(target.pid) }.value
            if focused == window {
                guard let document = await WindowTarget.captureDocument(of: window),
                      await Task.detached(priority: .userInitiated, operation: { Self.exactFocus(target.pid) }).value == window,
                      frontmost() == target.pid, target.stillRuns, !Task.isCancelled, !IsSecureEventInputEnabled(),
                      !userInteracted(since: startedAt), ContinuousClock.now < deadline else { return nil }
                var adopted = target
                adopted.window = window
                adopted.document = document
                return adopted
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return nil
    }

    private nonisolated static func recordIsCurrent(_ record: WindowInventory.Record, requiringOnScreen: Bool = false) -> Bool {
        guard let rows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return false }
        return WindowInventory.isCurrent(record, in: rows, requiringOnScreen: requiringOnScreen)
    }

    private nonisolated static func exactFocus(_ pid: pid_t) -> UserWindowRef? {
        let app = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(app, WindowReader.keyMessagingTimeout) == .success,
              let window = WindowReader.element(app, kAXFocusedWindowAttribute),
              AXUIElementSetMessagingTimeout(window, WindowReader.keyMessagingTimeout) == .success,
              WindowReader.ordinaryWindow(window) else { return nil }
        return UserWindowRef(element: window)
    }

    struct ComputerFocus: Equatable, Sendable {
        let window: UserWindowRef
        let surface: UserWindowRef
    }

    /// What the landing rule reads of the app: live, or given in a test of the rule itself.
    struct LandingReaders: Sendable {
        let focus: @Sendable (pid_t) -> ComputerFocus?
        let listed: @Sendable (pid_t) -> [WindowInventory.Record]?
        let bounds: @Sendable (UserWindowRef) -> CGRect?
        /// How long a press's focus is watched for the app to move it, and how long a new window it focused is
        /// waited for in the window server's list: ceilings, past which a focus that stayed is a plain press and an
        /// unlisted window is unconfirmed.
        var settle: Duration = .milliseconds(1_000)
        var listWait: Duration = .milliseconds(500)

        static let live = LandingReaders(focus: { AXWindowDriver.computerFocus($0) },
                                         listed: { AXWindowDriver.desktopRecords(ownedBy: $0) },
                                         bounds: { WindowReader.bounds(of: $0.element) })
    }

    private nonisolated static func computerFocus(_ pid: pid_t) -> ComputerFocus? {
        let app = AXUIElementCreateApplication(pid)
        let timeout = WindowReader.keyMessagingTimeout
        guard !IsSecureEventInputEnabled(), AXUIElementSetMessagingTimeout(app, timeout) == .success,
              let reported = WindowReader.element(app, kAXFocusedWindowAttribute),
              WindowReader.safeComputerElement(reported, ownedBy: pid),
              let role = WindowReader.string(reported, kAXRoleAttribute),
              case .value(let focused) = WindowReader.readElement(app, kAXFocusedUIElementAttribute) else { return nil }
        let top: AXUIElement?
        if let focused {
            guard WindowReader.safeComputerElement(focused, ownedBy: pid),
                  case .value(let observed) = WindowReader.readElement(focused, kAXTopLevelUIElementAttribute) else { return nil }
            top = observed
        } else {
            top = nil
        }
        let result: ComputerFocus
        if role == kAXSheetRole {
            guard top.map({ CFEqual($0, reported) }) ?? true,
                  let parent = WindowReader.element(reported, kAXWindowAttribute),
                  WindowReader.safeComputerElement(parent, ownedBy: pid),
                  WindowReader.string(parent, kAXRoleAttribute) == kAXWindowRole else { return nil }
            result = ComputerFocus(window: UserWindowRef(element: parent), surface: UserWindowRef(element: reported))
        } else {
            guard role == kAXWindowRole || role == "AXDialog" else { return nil }
            let root = UserWindowRef(element: reported)
            if let top, !CFEqual(top, reported) {
                guard WindowReader.safeComputerElement(top, ownedBy: pid),
                      let role = WindowReader.string(top, kAXRoleAttribute), role == kAXSheetRole || role == "AXDialog",
                      let parent = WindowReader.element(top, kAXWindowAttribute), CFEqual(parent, reported) else { return nil }
                result = ComputerFocus(window: root, surface: UserWindowRef(element: top))
            } else {
                // An attached dialog or sheet requires a positive match from the focused control.
                guard WindowReader.hasNoAttachedDialog(reported) else { return nil }
                result = ComputerFocus(window: root, surface: root)
            }
        }
        guard let confirmedWindow = WindowReader.element(app, kAXFocusedWindowAttribute), CFEqual(confirmedWindow, reported),
              case .value(let confirmedFocus) = WindowReader.readElement(app, kAXFocusedUIElementAttribute),
              confirmedFocus.map(UserWindowRef.init) == focused.map(UserWindowRef.init),
              !IsSecureEventInputEnabled() else { return nil }
        if let focused {
            guard WindowReader.safeComputerElement(focused, ownedBy: pid),
                  case .value(let confirmedTop) = WindowReader.readElement(focused, kAXTopLevelUIElementAttribute),
                  confirmedTop.map(UserWindowRef.init) == top.map(UserWindowRef.init) else { return nil }
        }
        if result.surface == result.window {
            guard WindowReader.hasNoAttachedDialog(reported) else { return nil }
        }
        guard !IsSecureEventInputEnabled() else { return nil }
        return result
    }

    /// The app in front: as it is, or brought there from MetaWhisp — where a typed request comes from — never taken
    /// back from another app the user went to.
    private func reach(_ pid: pid_t) async -> Bool {
        guard !Task.isCancelled else { return false }
        let front = frontmost()
        if front == pid { return true }
        guard front == ProcessInfo.processInfo.processIdentifier else { return false }
        return await bringForward(pid) && !Task.isCancelled
    }

    func matchesIdentity(_ handle: WindowHandle) async -> Bool {
        guard let element = handle.element, let expected = handle.identity, expected.enabled else { return false }
        return await Task.detached(priority: .userInitiated) {
            WindowReader.identity(of: element, matching: expected) == expected
        }.value
    }

    func text(of handle: WindowHandle) async -> String? {
        guard let element = handle.element, let identity = handle.identity else { return nil }
        var metadata = identity
        metadata.valueDigest = nil
        let expected = metadata
        return await Task.detached(priority: .userInitiated) {
            Self.wholeText(of: element, matching: expected)
        }.value
    }

    /// Read each range only while the field still has the same metadata and is safe to read.
    private nonisolated static func wholeText(of element: AXUIElement, matching expected: WindowControlIdentity) -> String? {
        func canRead() -> Bool {
            !IsSecureEventInputEnabled() && WindowReader.identity(of: element, includeValue: false, matching: expected) == expected
        }
        guard canRead() else { return nil }
        var count: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &count) == .success,
           let total = count as? Int, total > 0 {
            var text = ""
            var at = 0
            while at < total {
                guard canRead() else { return nil }
                var range = CFRange(location: at, length: min(4_000, total - at))
                guard let value = AXValueCreate(.cfRange, &range) else { return nil }
                var part: CFTypeRef?
                guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                                 value, &part) == .success, let piece = part as? String
                else { break }
                text += piece
                at += range.length
            }
            if (text as NSString).length == total { return text }
        }
        return canRead() ? WindowReader.string(element, kAXValueAttribute) : nil
    }

    /// The element that has the focus in the app now.
    nonisolated static func focusedElement(of pid: pid_t) -> AXUIElement? {
        WindowReader.element(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute)
    }

    func paste(_ part: String, at range: NSRange, into handle: WindowHandle, expecting before: String) async -> PasteOutcome {
        guard let element = handle.element else { return .notSent }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        guard await reach(pid), !IsSecureEventInputEnabled(), await matchesIdentity(handle) else { return .notSent }
        let placed = await Task.detached(priority: .userInitiated) { () -> Bool in
            guard !IsSecureEventInputEnabled(), let expected = handle.identity,
                  WindowReader.identity(of: element, matching: expected) == expected else { return false }
            _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            guard let focused = Self.focusedElement(of: pid), CFEqual(focused, element) else { return false }
            var cf = CFRange(location: range.location, length: range.length)
            guard let value = AXValueCreate(.cfRange, &cf) else { return false }
            return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success
        }.value
        guard placed else { return .notSent }
        try? await Task.sleep(for: .milliseconds(100))
        // Right before the paste: no Stop, the app in front, this field focused, its text as read.
        guard !Task.isCancelled, frontmost() == pid else { return .notSent }
        let stillFocused = await Task.detached(priority: .userInitiated) {
            Self.focusedElement(of: pid).map { CFEqual($0, element) } ?? false
        }.value
        guard stillFocused else { return .notSent }
        guard await text(of: handle) == before else { return .changed }
        let borrowed = PasteboardReplacementTransaction(pasteboard: .general)
        defer { borrowed.restoreIfOwned() }
        guard borrowed.prepare(replacement: part), borrowed.stillOwns(contents: part) else { return .notSent }
        // The last check, right before ⌘V: no Stop, the app in front, this field still focused, the selection the
        // one placed (review: another field or another caret within the app must not take the paste).
        let ready = await Task.detached(priority: .userInitiated) { () -> Bool in
            guard !IsSecureEventInputEnabled(), let expected = handle.identity,
                  WindowReader.identity(of: element, matching: expected) == expected,
                  let focused = Self.focusedElement(of: pid), CFEqual(focused, element) else { return false }
            if range.length > 0, let text = WindowReader.string(element, kAXSelectedTextAttribute) {
                let original = before as NSString
                guard range.location <= original.length, range.length <= original.length - range.location,
                      text == original.substring(with: range) else { return false }
            }
            guard let focused = Self.focusedElement(of: pid), CFEqual(focused, element) else { return false }
            var selected: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &selected) == .success,
                  let selected, CFGetTypeID(selected) == AXValueGetTypeID() else { return false }
            var now = CFRange()
            AXValueGetValue(selected as! AXValue, .cfRange, &now)
            return now.location == range.location && now.length == range.length
        }.value
        // The clipboard still ours, after that read: a copy made meanwhile is the user's and is never pasted.
        guard ready, !Task.isCancelled, !IsSecureEventInputEnabled(), frontmost() == pid,
              borrowed.stillOwns(contents: part) else { return .notSent }
        for key in AXHands.pasteKeys() { key.postToPid(pid) }
        // The clipboard goes back only after the paste was taken, or long after — the waits are not cut by a Stop: a
        // slow app reads the clipboard when it handles the keys, and must never paste the user's own.
        for _ in 0..<300 {
            if let now = await text(of: handle), now != before { return .sent(landed: true) }
            await HereHands.rest(.milliseconds(20))
        }
        return .sent(landed: false)
    }

    func press(_ handle: WindowHandle, of pid: pid_t, following origin: WindowPressOrigin?) async -> PressOutcome {
        guard let element = handle.element else { return .notPressed("that control is gone.") }
        if origin != nil {
            guard frontmost() == pid else { return .notPressed("the user is not in that window.") }
        } else {
            guard await reach(pid) else { return .notPressed("the user is not in that window.") }
        }
        guard !Task.isCancelled else { return .notPressed("stopped.") }
        if let origin, origin.visualWebArea != nil {
            return await Self.pressExactPointer(on: element, handle: handle, from: origin)
        }
        let ownPress = await Task.detached(priority: .userInitiated) { () -> Bool in
            var actions: CFArray?
            _ = AXUIElementCopyActionNames(element, &actions)
            return ((actions as? [String]) ?? []).contains(kAXPressAction)
        }.value
        if ownPress {
            if let origin { return await directPress(handle, from: origin) }
            // Right before the press: no Stop, the app in front.
            guard !Task.isCancelled, frontmost() == pid else { return .notPressed("the user is not in that window.") }
            guard let expected = handle.identity, expected.enabled else { return .notPressed("that control changed.") }
            let done = await Task.detached(priority: .userInitiated) {
                guard WindowReader.identity(of: element, matching: expected) == expected else { return false }
                return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
            }.value
            if done { return .pressed() }
        }
        // No press of its own (most web buttons, Telegram's): a click where it is shown, as a person clicks — only
        // when that very control is what is under the point.
        if let origin { return await Self.pressExactPointer(on: element, handle: handle, from: origin) }
        guard await matchesIdentity(handle), !Task.isCancelled, frontmost() == pid
        else { return .notPressed("that control changed.") }
        _ = await Task.detached(priority: .userInitiated) {
            AXUIElementPerformAction(element, "AXScrollToVisible" as CFString)
        }.value
        try? await Task.sleep(for: .milliseconds(100))
        guard let point = await Task.detached(priority: .userInitiated, operation: { () -> CGPoint? in
            guard let expected = handle.identity, WindowReader.identity(of: element, matching: expected) == expected,
                  let center = Self.center(of: element), Self.isUnder(center, element: element, pid: pid) else { return nil }
            return center
        }).value else { return .notPressed("something else is over that control.") }
        guard !Task.isCancelled, frontmost() == pid else { return .notPressed("the user is not in that window.") }
        let source = CGEventSource(stateID: .hidSystemState)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
        return .pressed()
    }

    private nonisolated static func pressExactPointer(on element: AXUIElement, handle: WindowHandle,
                                                      from origin: WindowPressOrigin) async -> PressOutcome {
        let pid = origin.target.pid
        let refusal = PressOutcome.notPressed("the observed window or pointer target changed.")
        guard let observed = origin.pointerWindow, observed.pid == pid, origin.surface.pid == pid,
              origin.surface.launched == origin.target.launched, let surface = origin.surface.window,
              let expected = handle.identity, expected.enabled else { return refusal }
        return await withTaskGroup(of: PressOutcome.self) { group in
            group.addTask(priority: .userInitiated) {
                func ownsTarget() -> Bool {
                    !Task.isCancelled && Self.ownsMenuApp(origin)
                        && (origin.visualWebArea == nil || ScreenContextService.permitsVisualPlayback(in: origin.target))
                }
                func matchesPage(_ focus: ComputerFocus) -> Bool {
                    if let webArea = origin.visualWebArea {
                        guard let page = WindowReader.webDocument(of: focus.window.element) else { return false }
                        return page.url == origin.pointerAddress && UserWindowRef(element: page.element) == webArea
                    }
                    return origin.pointerAddress.map { WindowReader.document(of: focus.window.element) == $0 } ?? true
                }
                guard ownsTarget(), let focus = Self.computerFocus(pid), focus.surface == surface,
                      Self.recordIsCurrent(observed, requiringOnScreen: true),
                      WindowReader.bounds(of: focus.window.element) == observed.bounds,
                      WindowReader.identity(of: element, matching: expected) == expected,
                      matchesPage(focus),
                      ownsTarget() else { return refusal }
                if origin.visualWebArea == nil {
                    _ = AXUIElementPerformAction(element, "AXScrollToVisible" as CFString)
                    try? await Task.sleep(for: .milliseconds(100))
                }
                guard ownsTarget(), WindowReader.identity(of: element, matching: expected) == expected,
                      let point = origin.visualWebArea == nil ? Self.center(of: element) : origin.visualPoint,
                      let rows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
                          as? [[String: Any]],
                      WindowInventory.permitsPointer(point, in: observed, rows: rows),
                      Self.isUnder(point, element: element, pid: pid),
                      matchesPage(focus),
                      Self.computerFocus(pid) == focus, WindowReader.bounds(of: focus.window.element) == observed.bounds,
                      ownsTarget() else { return refusal }
                let source = CGEventSource(stateID: .hidSystemState)
                guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
                      let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
                else { return .notPressed("the system could not create the pointer event.") }
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
                return .pressed()
            }
            return await group.next() ?? refusal
        }
    }

    private func directPress(_ handle: WindowHandle, from origin: WindowPressOrigin) async -> PressOutcome {
        let target = origin.target
        let pid = target.pid
        guard let from = origin.surface.window, origin.surface.pid == pid, origin.surface.launched == target.launched,
              let expected = handle.identity, expected.enabled else {
            return .notPressed("that control changed.")
        }
        let outcome = await withTaskGroup(of: PressOutcome.self) { group in
            group.addTask(priority: .userInitiated) {
                func stillInApp() -> Bool {
                    !Task.isCancelled && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
                        && target.stillRuns && !Self.hardwareInput(since: origin.startedAt) && !IsSecureEventInputEnabled()
                }
                guard let element = handle.element, stillInApp(),
                      let beforeFocus = Self.computerFocus(pid), beforeFocus.surface == from else {
                    return .notPressed("the window or focus changed.")
                }
                let previousRecords = Self.desktopRecords(ownedBy: pid)
                let previousBounds = WindowReader.bounds(of: beforeFocus.window.element)
                guard WindowReader.identity(of: element, matching: expected) == expected,
                      Self.computerFocus(pid) == beforeFocus, stillInApp() else { return .notPressed("that control changed.") }
                let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
                guard result == .success else {
                    return result == .cannotComplete ? .unconfirmedAfterPress : .notPressed("the app did not confirm the press.")
                }
                return await Self.landing(of: target, from: beforeFocus, records: previousRecords, bounds: previousBounds,
                                          stillInApp: stillInApp, readers: .live)
            }
            return await group.next() ?? .notPressed("stopped.")
        }
        return await withLandingDocument(outcome, from: origin)
    }

    /// Where the app's focus went after the errand's own press or menu command: still the surface it left, another
    /// surface of the same window (a sheet), or one new window of the app that the window server lists now and did not
    /// list before. Anything else is unconfirmed. One rule for both, because a menu command opens windows as a press
    /// does (live run J11, 2026-12-08: File > New opened Untitled and the errand ended at its next act).
    private nonisolated static func landing(of target: WindowTarget, from beforeFocus: ComputerFocus,
                                            records previousRecords: [WindowInventory.Record]?,
                                            bounds previousBounds: CGRect?, stillInApp: () -> Bool,
                                            readers: LandingReaders) async -> PressOutcome {
        let pid = target.pid
        guard stillInApp(), var afterFocus = readers.focus(pid) else { return .unconfirmedAfterPress }
        // An app acts on a press after the press returned: TextEdit focused File > New's window 410–435 ms after its
        // press returned (live J11 rerun, 2026-12-09). The focus is watched until it moves, up to `settle` (one poll
        // past it at most). Accepted trade-off (reviews of 4e6bc40): a window the same app opens by itself within
        // that second, with no input from the user, is taken for the press's; it must still be newly listed, alone at
        // its bounds, and its document is read again before the errand goes on there.
        let pressed = ContinuousClock.now
        while afterFocus == beforeFocus, ContinuousClock.now < pressed + readers.settle {
            try? await Task.sleep(for: landingPoll)
            guard stillInApp(), let focus = readers.focus(pid) else { return .unconfirmedAfterPress }
            afterFocus = focus
        }
        if afterFocus == beforeFocus { return .pressed(direct: true) }
        var destination = target
        destination.window = afterFocus.surface
        if afterFocus.window == beforeFocus.window {
            guard stillInApp() else { return .unconfirmedAfterPress }
            return .pressed(transition: destination, direct: true)
        }
        guard let before = previousRecords, let previousBounds,
              before.filter({ $0.bounds == previousBounds }).count == 1,
              let bounds = readers.bounds(afterFocus.window) else { return .unconfirmedAfterPress }
        // AX may see the result before the window server lists it (30–80 ms later in the same run). Keep checking only
        // that same candidate, up to `listWait`.
        let focused = ContinuousClock.now
        while true {
            guard stillInApp(), readers.focus(pid) == afterFocus,
                  let after = readers.listed(pid) else { return .unconfirmedAfterPress }
            let matches = after.filter { $0.bounds == bounds }
            if matches.isEmpty, ContinuousClock.now < focused + readers.listWait {
                try? await Task.sleep(for: landingPoll)
                continue
            }
            guard matches.count == 1, let record = matches.first,
                  !before.contains(where: { $0.id == record.id }), stillInApp() else { return .unconfirmedAfterPress }
            return .pressed(transition: destination, direct: true)
        }
    }

    private nonisolated static let landingPoll: Duration = .milliseconds(25)

    /// After a command chosen from a window's menu: where it landed, by the press's rule. A quit or a close ends or
    /// closes what it was chosen in, and its own check tells how it went (the app gone or another window in front is
    /// its success, never an unconfirmed landing); a save does neither and lands as any command. A menu-only app has no
    /// window to compare with: a plain press.
    nonisolated static func afterMenuCommand(_ chosen: PressOutcome, from origin: WindowPressOrigin,
                                             focus initial: ComputerFocus?, records: [WindowInventory.Record]?,
                                             bounds: CGRect?, stillInApp: () -> Bool,
                                             readers: LandingReaders = .live) async -> PressOutcome {
        guard case .pressed = chosen, !origin.commits.contains(where: \.endsWhereChosen), let initial else { return chosen }
        return await landing(of: origin.target, from: initial, records: records, bounds: bounds,
                             stillInApp: stillInApp, readers: readers)
    }

    /// A landing in another surface carries that surface's document, read while the focus still holds it.
    private func withLandingDocument(_ outcome: PressOutcome, from origin: WindowPressOrigin) async -> PressOutcome {
        let target = origin.target
        let pid = target.pid
        guard case .pressed(let transition?, _) = outcome, let window = transition.window else { return outcome }
        guard let document = await WindowTarget.captureDocument(of: window, allowingUntitledNative: true),
              await Task.detached(priority: .userInitiated, operation: { Self.computerFocus(pid)?.surface }).value == window,
              !Task.isCancelled, target.stillRuns, frontmost() == pid, !IsSecureEventInputEnabled(),
              !userInteracted(since: origin.startedAt) else { return .unconfirmedAfterPress }
        var destination = transition
        destination.document = document
        return .pressed(transition: destination, direct: true)
    }

    private nonisolated static func desktopRecords(ownedBy pid: pid_t) -> [WindowInventory.Record]? {
        guard let rows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
        return WindowInventory.records(in: rows, ownedBy: pid)
    }

    func pressKey(_ key: WindowKeyStroke, in target: WindowTarget, on page: ObservedPage,
                  startedAt: TimeInterval) async -> PressOutcome {
        let pid = target.pid
        guard let surface = page.windowObservation?.surface, let window = surface.window,
              surface.pid == pid, surface.launched == target.launched,
              WindowInventory.mayList(bundleID: target.bundleID), frontmost() == pid, target.stillRuns,
              !Task.isCancelled, !IsSecureEventInputEnabled(), !userInteracted(since: startedAt)
        else { return .notPressed("the window or keyboard focus changed.") }

        let player = WindowKeyRails.isPlayerShortcut(key)
        let address = page.url
        let deadline = ContinuousClock.now + WindowTarget.captureLimit
        return await withTaskGroup(of: PressOutcome.self) { group in
            group.addTask(priority: .userInitiated) {
                let app = AXUIElementCreateApplication(pid)
                let focusChanged = PressOutcome.notPressed("the window or keyboard focus changed.")
                guard !Task.isCancelled, ContinuousClock.now < deadline else { return focusChanged }
                guard AXUIElementSetMessagingTimeout(app, WindowReader.keyMessagingTimeout) == .success,
                      let active = WindowReader.element(app, kAXFocusedWindowAttribute), CFEqual(active, window.element),
                      let focused = WindowReader.element(app, kAXFocusedUIElementAttribute),
                      let live = WindowReader.keyFocus(of: focused, within: active, player: player, until: deadline)
                else { return .notPressed("that key is left to the user in this window.") }

                // No asynchronous hop between the final focus check and the keyboard pair.
                guard let events = key.events(source: CGEventSource(stateID: .hidSystemState)),
                      !Task.isCancelled, ContinuousClock.now < deadline,
                      let currentWindow = WindowReader.element(app, kAXFocusedWindowAttribute), CFEqual(currentWindow, active),
                      let current = WindowReader.element(app, kAXFocusedUIElementAttribute), CFEqual(current, focused)
                else { return focusChanged }
                let liveAddress = live.webArea.flatMap(WindowReader.webAddress)
                guard (!player || liveAddress == address),
                      WindowKeyRails.permits(key, focus: live.focus, address: liveAddress)
                else { return .notPressed("that key is left to the user in this window.") }
                guard !IsSecureEventInputEnabled(), target.stillRuns,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, !Self.hardwareInput(since: startedAt),
                      !Task.isCancelled, ContinuousClock.now < deadline
                else { return focusChanged }
                defer { events.up.post(tap: .cghidEventTap) }
                events.down.post(tap: .cghidEventTap)
                return .pressed()
            }
            return await group.next() ?? .notPressed("stopped.")
        }
    }

    func chooseMenu(_ path: WindowMenuPath, from origin: WindowPressOrigin) async -> PressOutcome {
        let target = origin.target
        let pid = target.pid
        let expected = origin.surface.window
        guard (expected == nil) == target.menuOnly, origin.surface.pid == pid, origin.surface.launched == target.launched,
              WindowInventory.mayList(bundleID: target.bundleID) else { return .notPressed("the origin window changed.") }
        let outcome = await withTaskGroup(of: PressOutcome.self) { group in
            group.addTask(priority: .userInitiated) {
                func ownsApp() -> Bool {
                    Self.ownsMenuApp(origin)
                }
                guard ownsApp(), !Task.isCancelled else { return .notPressed("the origin app changed.") }
                let initial = expected == nil ? nil : Self.computerFocus(pid)
                if let expected {
                    guard initial?.surface == expected else { return .notPressed("the origin window changed.") }
                } else {
                    guard Self.hasNoAXWindow(pid) else { return .notPressed("the app now exposes a window.") }
                }
                var previousRecords: [WindowInventory.Record]?
                var previousBounds: CGRect?
                let chosen = await WindowMenu.choose(path, pid: pid, allowing: origin.commits, ownsApp: ownsApp, beforePress: {
                    // What the landing is compared with, read as a press reads it: just before the last checks and the item.
                    guard let initial else { return }
                    previousRecords = Self.desktopRecords(ownedBy: pid)
                    previousBounds = WindowReader.bounds(of: initial.window.element)
                }) { menuIsOpen in
                    guard ownsApp() else { return false }
                    guard let initial else { return Self.hasNoAXWindow(pid) }
                    if !menuIsOpen { return Self.computerFocus(pid) == initial }
                    let app = AXUIElementCreateApplication(pid)
                    guard AXUIElementSetMessagingTimeout(app, WindowReader.keyMessagingTimeout) == .success,
                          let reported = WindowReader.element(app, kAXFocusedWindowAttribute),
                          WindowReader.safeComputerElement(reported, ownedBy: pid) else { return false }
                    let window = UserWindowRef(element: reported)
                    return window == initial.window || window == initial.surface
                }
                // A command from a window's menu lands where a press would: the same rule tells where it went.
                return await Self.afterMenuCommand(chosen, from: origin, focus: initial, records: previousRecords,
                                                   bounds: previousBounds) { !Task.isCancelled && ownsApp() }
            }
            return await group.next() ?? .notPressed("stopped.")
        }
        return await withLandingDocument(outcome, from: origin)
    }

    func resolveMenuShortcut(_ key: WindowKeyStroke, from origin: WindowPressOrigin) async -> WindowMenuPath? {
        let target = origin.target
        let pid = target.pid
        let expected = origin.surface.window
        guard WindowKeyRails.permitsMenuShortcut(key, allowing: origin.commits), (expected == nil) == target.menuOnly,
              origin.surface.pid == pid, origin.surface.launched == target.launched,
              WindowInventory.mayList(bundleID: target.bundleID) else { return nil }
        return await withTaskGroup(of: WindowMenuPath?.self) { group in
            group.addTask(priority: .userInitiated) {
                func stillOwnsSurface() -> Bool {
                    if let expected { return Self.computerFocus(pid)?.surface == expected }
                    return Self.hasNoAXWindow(pid)
                }
                guard Self.ownsMenuApp(origin), stillOwnsSurface(),
                      let found = WindowMenu.shortcutPath(key, pid: pid, allowing: origin.commits,
                                                          ownsApp: { Self.ownsMenuApp(origin) }),
                      stillOwnsSurface(), Self.ownsMenuApp(origin), !Task.isCancelled else { return nil }
                return found
            }
            return await group.next() ?? nil
        }
    }

    private nonisolated static func ownsMenuApp(_ origin: WindowPressOrigin) -> Bool {
        let target = origin.target
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid && target.stillRuns
            && !IsSecureEventInputEnabled() && !Self.hardwareInput(since: origin.startedAt)
    }

    /// Whether `element` — or what is inside it — is what the screen has at `point`, in the app `pid`.
    nonisolated static func isUnder(_ point: CGPoint, element: AXUIElement, pid: pid_t) -> Bool {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success,
              var at = hit else { return false }
        var hitPid: pid_t = 0
        AXUIElementGetPid(at, &hitPid)
        guard hitPid == pid else { return false }
        for _ in 0..<12 {
            if CFEqual(at, element) { return true }
            guard let parent = WindowReader.element(at, kAXParentAttribute) else { return false }
            at = parent
        }
        return false
    }

    nonisolated static func center(of element: AXUIElement) -> CGPoint? {
        guard let bounds = WindowReader.bounds(of: element) else { return nil }
        return CGPoint(x: bounds.midX, y: bounds.midY)
    }

    func pressReturn(in handle: WindowHandle, expecting text: String, of pid: pid_t) async -> Bool {
        guard let element = handle.element, await reach(pid), !IsSecureEventInputEnabled(),
              await self.text(of: handle) == text else { return false }
        let focused = await Task.detached(priority: .userInitiated) {
            Self.focusedElement(of: pid).map { CFEqual($0, element) } ?? false
        }.value
        guard focused, !Task.isCancelled, !IsSecureEventInputEnabled(), frontmost() == pid else { return false }
        let source = CGEventSource(stateID: .hidSystemState)
        guard let events = WindowKeyStroke.returnKey.events(source: source) else { return false }
        defer { events.up.postToPid(pid) }
        events.down.postToPid(pid)
        return true
    }

    func scroll(down: Bool, pages: Double, in pid: pid_t) async {
        guard await reach(pid), !Task.isCancelled else { return }
        let lines = Int32((down ? -1 : 1) * max(1, pages * 10))
        CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0)?
            .postToPid(pid)
    }
}
