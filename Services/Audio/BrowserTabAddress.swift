import AppKit
import ApplicationServices

/// TASK-28 — the address of the page in a browser's focused window, which names a call where the window title does
/// not: a web area under the window carries it as `AXURL`. Measured on the owner's Mac on 2026-12-01: Dia 3 elements
/// and 29 ms to a Meet room's address, Chrome 10 and 23 ms, Safari 7 and 67 ms, with no accessibility switch turned
/// on in any of them.
enum BrowserTabAddress {
    /// How long a caller waits; the call detector asks every second, so a slow browser costs at most this.
    static let limit: Duration = .milliseconds(300)
    /// How long the walk itself may run, whatever the caller does: a browser that stops answering ends the walk here
    /// rather than at each element's own timeout.
    static let walkBudget: TimeInterval = 0.25
    /// Bounds on the walk from the window down to its pages.
    static let maxElements = 400
    static let maxDepth = 30

    /// A page found under the window: its address, and how much of the window it takes.
    struct Area: Equatable {
        let url: URL?
        let size: CGSize
    }

    /// Reads under way, one per app: the detector asks every second, and a browser that stops answering must not
    /// collect a new walk each second.
    final class InFlight: @unchecked Sendable {
        private let lock = NSLock()
        private var pids: Set<pid_t> = []

        func begin(_ pid: pid_t) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return pids.insert(pid).inserted
        }

        func end(_ pid: pid_t) {
            lock.lock(); defer { lock.unlock() }
            pids.remove(pid)
        }
    }

    static let reads = InFlight()

    /// What a read knows about the front page. Codex review of TASK-28, round 2: a read that could not be made — busy,
    /// past the deadline, an Accessibility call that failed, a walk out of budget before it found a page — is
    /// `unknown`, never "no address" and never an old address: the gate keeps its state on it.
    enum Page: Equatable, Sendable {
        case address(URL)
        case none
        case unknown

        var url: URL? {
            if case .address(let url) = self { return url }
            return nil
        }
    }

    /// What the focused window of `pid` shows when `bundleID` is a browser, read off the caller's thread: `none` for
    /// any other app (its title is all there is), `unknown` while a read of the same app is under way or past `limit`.
    ///
    /// The mark that a read is under way is taken inside the work, beside its own release: a read cancelled before
    /// its work starts marks nothing (Codex review of TASK-28, P2).
    @MainActor
    static func read(pid: pid_t, bundleID: String) async -> Page {
        guard BrowserIdentity.isBrowser(bundleID) else { return .none }
        return await Deadline.run(within: limit) { () -> Page in
            guard reads.begin(pid) else { return .unknown }
            defer { reads.end(pid) }
            return readNow(pid: pid)
        } ?? .unknown
    }

    /// A walk that could not read everything is `unknown`, whatever it found: with the main page's address unread
    /// and a side panel's read, the panel would say "no call" (Codex review of TASK-28, round 3). A complete walk
    /// gives the biggest page's address, or `none`. Measured 2026-12-01: Dia, Chrome and Safari read complete five
    /// times out of five.
    static func outcome(areas: [Area], incomplete: Bool) -> Page {
        if incomplete { return .unknown }
        if let url = pick(areas) { return .address(url) }
        return .none
    }

    /// The biggest page that names an address: a window can hold more than one — Dia's assistant beside the tab,
    /// Arc's split view — and the tab is the biggest of them.
    static func pick(_ areas: [Area]) -> URL? {
        areas.filter { $0.url != nil }.max { $0.size.width * $0.size.height < $1.size.width * $1.size.height }?.url
    }

    /// The same as `read`, synchronously, on whatever thread calls it.
    nonisolated static func readNow(pid: pid_t) -> Page {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var walk = Walk(left: maxElements, until: Date().addingTimeInterval(walkBudget))
        guard let window = element(kAXFocusedWindowAttribute, of: app, walk: &walk)
                ?? element(kAXMainWindowAttribute, of: app, walk: &walk)
        else { return walk.incomplete ? .unknown : .none }
        collectAreas(under: window, depth: 0, walk: &walk)
        return outcome(areas: walk.areas, incomplete: walk.incomplete)
    }

    private struct Walk {
        var left: Int
        let until: Date
        var areas: [Area] = []
        /// Something could not be read: an Accessibility call failed, or the walk ran out of budget.
        var incomplete = false
    }

    /// Whether `error` means the app answered that there is nothing there, as opposed to not answering.
    private nonisolated static func answered(_ error: AXError) -> Bool {
        error == .success || error == .noValue || error == .attributeUnsupported
    }

    /// Every page under `element`, without going into a page's own content.
    private nonisolated static func collectAreas(under element: AXUIElement, depth: Int, walk: inout Walk) {
        guard walk.left > 0, Date() < walk.until else { walk.incomplete = true; return }
        guard depth < maxDepth else { return }
        walk.left -= 1
        AXUIElementSetMessagingTimeout(element, 0.25)
        var role: CFTypeRef?
        let roleError = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        if !answered(roleError) { walk.incomplete = true }
        if (role as? String) == "AXWebArea" {
            walk.areas.append(Area(url: address(of: element, walk: &walk), size: size(of: element)))
            return
        }
        var children: CFTypeRef?
        let childrenError = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
        guard childrenError == .success, let list = children as? [AXUIElement] else {
            if !answered(childrenError) { walk.incomplete = true }
            return
        }
        for child in list { collectAreas(under: child, depth: depth + 1, walk: &walk) }
    }

    private nonisolated static func address(of area: AXUIElement, walk: inout Walk) -> URL? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(area, kAXURLAttribute as CFString, &value)
        guard error == .success, let value else {
            if !answered(error) { walk.incomplete = true }
            return nil
        }
        if let url = value as? URL { return url }
        return (value as? String).flatMap(URL.init(string:))
    }

    private nonisolated static func size(of area: AXUIElement) -> CGSize {
        var value: CFTypeRef?
        var size = CGSize.zero
        guard AXUIElementCopyAttributeValue(area, kAXSizeAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXValueGetTypeID() else { return size }
        AXValueGetValue(value as! AXValue, .cgSize, &size)
        return size
    }

    private nonisolated static func element(_ attribute: String, of parent: AXUIElement, walk: inout Walk) -> AXUIElement? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(parent, attribute as CFString, &value)
        guard error == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            if !answered(error) { walk.incomplete = true }
            return nil
        }
        return (value as! AXUIElement)
    }
}
