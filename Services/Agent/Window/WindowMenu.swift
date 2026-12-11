import ApplicationServices
import CoreGraphics
import Foundation

struct WindowMenuPath: Sendable {
    let titles: [String]
    let requiredShortcut: WindowKeyStroke?

    init?(_ path: String, requiredShortcut: WindowKeyStroke? = nil) {
        guard path.count <= 480, !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let titles = path.components(separatedBy: ">").map { $0.trimmingCharacters(in: .whitespaces) }
        guard (2...5).contains(titles.count), titles.allSatisfy({ !$0.isEmpty && $0.count <= 96 }) else { return nil }
        self.titles = titles
        self.requiredShortcut = requiredShortcut
    }

    static func uniqueEnabledIndex(_ title: String, in items: [(title: String?, enabled: Bool)]) -> Int? {
        let matches = items.indices.filter { items[$0].title == title }
        guard matches.count == 1, let index = matches.first, items[index].enabled else { return nil }
        return index
    }
}

struct WindowMenuShortcut {
    let character: String?
    let virtualKey: Int?
    let modifiers: UInt32

    func matches(_ key: WindowKeyStroke) -> Bool {
        // AX menu flags imply Command unless the NoCommand bit is set.
        guard modifiers & ~0xF == 0 else { return false }
        var flags: CGEventFlags = []
        if modifiers & 1 != 0 { flags.insert(.maskShift) }
        if modifiers & 2 != 0 { flags.insert(.maskAlternate) }
        if modifiers & 4 != 0 { flags.insert(.maskControl) }
        if modifiers & 8 == 0 { flags.insert(.maskCommand) }
        guard key.flags == flags else { return false }
        if let logical = key.unicode, let character, !character.isEmpty {
            return character.lowercased() == logical.lowercased()
        }
        // Some apps report zero as the default virtual key for an unbound item.
        return virtualKey == Int(key.keyCode) && virtualKey != 0
    }
}

enum WindowMenuOnlyScope {
    static func confirmsNoWindow(focused: AXError, main: AXError, listed: AXError, listIsEmpty: Bool,
                                 focusedTopLevel: AXError? = nil) -> Bool {
        let surfaces = [focused, main] + (focusedTopLevel.map { [$0] } ?? [])
        guard surfaces.allSatisfy({ $0 == .noValue || $0 == .attributeUnsupported }) else { return false }
        switch listed {
        case .success: return listIsEmpty
        case .noValue: return true
        case .attributeUnsupported: return focused == .noValue || main == .noValue
        default: return false
        }
    }
}

enum WindowMenu {
    private struct Choice {
        let parent: AXUIElement
        let element: AXUIElement
        let title: String
        let topLevel: Bool
        let branch: AXUIElement?
    }

    enum MenuState { case closed, opened, unknown }
    enum ShortcutRead { case unbound, bound(WindowMenuShortcut), unreadable }

    /// Whether the item, its key equivalent read live, may be chosen: never one bound to a key the chord rail
    /// refuses (whatever the risk model said), never one whose binding cannot be read, and — when the errand asked
    /// for a shortcut — only the item that shortcut still binds to.
    static func mayChoose(_ read: ShortcutRead, requiredShortcut key: WindowKeyStroke?,
                          allowing commits: Set<WindowCommit> = []) -> Bool {
        switch read {
        case .unreadable: return false
        case .unbound: return key == nil
        case .bound(let binding):
            guard !WindowKeyRails.blocksMenuItem(binding, allowing: commits) else { return false }
            guard let key else { return true }
            return WindowKeyRails.permitsMenuShortcut(key, allowing: commits) && binding.matches(key)
        }
    }

    /// What an item on a key the user keeps is refused as (live J12 rerun, 2026-12-09: a Save told as "the menu path
    /// changed" was tried three times more).
    static let leftToUser = "that menu item is left to the user."

    /// Why the rail refuses an item, read live: on a key the user keeps it is the user's; unreadable, or no longer on
    /// the asked key, the path changed. Nil: it may be chosen.
    static func refusal(_ read: ShortcutRead, requiredShortcut key: WindowKeyStroke?,
                        allowing commits: Set<WindowCommit> = []) -> String? {
        guard !mayChoose(read, requiredShortcut: key, allowing: commits) else { return nil }
        if case .bound(let binding) = read, WindowKeyRails.blocksMenuItem(binding, allowing: commits) { return leftToUser }
        return pathChanged
    }

    static let pathChanged = "the menu path changed before it could be used."

    static func canAct(ownsFocus: () -> Bool, ownsApp: () -> Bool, withinBudget: () -> Bool) -> Bool {
        withinBudget() && ownsFocus() && ownsApp() && withinBudget()
    }

    static func shortcutPath(_ key: WindowKeyStroke, pid: pid_t, allowing commits: Set<WindowCommit> = [],
                             ownsApp: () -> Bool) -> WindowMenuPath? {
        let deadline = ContinuousClock.now + .seconds(1)
        let app = AXUIElementCreateApplication(pid)
        guard WindowKeyRails.permitsMenuShortcut(key, allowing: commits), let bar = menuBar(of: app, pid: pid) else { return nil }
        var found: WindowMenuPath?
        var remaining = 200
        // Why the scan found no item, for the log: a kind, never a title.
        var why = "no item on the chord"
        let began = ContinuousClock.now

        func visit(_ parent: AXUIElement, titles: [String]) -> Bool {
            guard titles.count < 5, let items = children(of: parent), items.count <= 160 else { return false }
            let topLevel = titles.isEmpty
            var skipSystemMenu = topLevel
            let expectedRole = topLevel ? kAXMenuBarItemRole : kAXMenuItemRole
            for item in items {
                guard remaining > 0, !Task.isCancelled, ContinuousClock.now < deadline, ownsApp(),
                      AXUIElementSetMessagingTimeout(item, WindowReader.keyMessagingTimeout) == .success,
                      let role = WindowReader.string(item, kAXRoleAttribute) else {
                    why = remaining <= 0 ? "more than 200 items" : ContinuousClock.now >= deadline ? "out of time"
                        : Task.isCancelled ? "stopped" : !ownsApp() ? "the app changed" : "an item could not be read"
                    return false
                }
                remaining -= 1
                guard role == expectedRole else { continue }
                if skipSystemMenu { skipSystemMenu = false; continue }
                guard WindowReader.safeComputerElement(item, ownedBy: pid), let branches = submenu(of: item, pid: pid) else {
                    why = "an item is protected or its submenu could not be read"
                    return false
                }
                if let branch = branches.first {
                    guard branches.count == 1, let title = WindowReader.string(item, kAXTitleAttribute) else {
                        why = "a submenu's item has no title or two menus"
                        return false
                    }
                    guard visit(branch, titles: titles + [WindowReader.menuTitle(title)]) else { return false }
                } else if !topLevel {
                    switch shortcut(of: item) {
                    case .unbound: continue
                    case .unreadable:
                        why = "an item's key could not be read"
                        return false
                    case .bound(let binding):
                        guard binding.matches(key) else { continue }
                        guard found == nil, let title = WindowReader.string(item, kAXTitleAttribute),
                              !(titles + [title]).contains(where: { $0.contains(">") }),
                              let path = WindowMenuPath((titles + [WindowReader.menuTitle(title)]).joined(separator: " > "),
                                                        requiredShortcut: key) else {
                            why = found == nil ? "the item's title could not be used" : "two items on the chord"
                            return false
                        }
                        found = path
                    }
                }
            }
            return true
        }

        let whole = visit(bar, titles: [])
        if whole, found != nil, !Task.isCancelled, ContinuousClock.now < deadline, ownsApp() { return found }
        if whole, found != nil { why = ContinuousClock.now >= deadline ? "out of time" : "the app changed" }
        NSLog("[WindowMenu] no menu item for the shortcut: %@ (%d items read, %d ms)", why, 200 - remaining,
              Int((ContinuousClock.now - began) / .milliseconds(1)))
        return nil
    }

    /// How long an opened menu is watched to say it is open. The 50 ms this waited before confirmed no menu of a live
    /// app (replay of 2026-12-03: every menu act in Calculator ended "the opened submenu could not be confirmed").
    static let openWait: Duration = .milliseconds(800)

    static func choose(_ path: WindowMenuPath, pid: pid_t, allowing commits: Set<WindowCommit> = [], ownsApp: () -> Bool,
                       beforePress: () -> Void = {}, ownsFocus: (Bool) -> Bool) async -> PressOutcome {
        let deadline = ContinuousClock.now + .seconds(4)
        let app = AXUIElementCreateApplication(pid)
        guard let bar = menuBar(of: app, pid: pid) else { return .notPressed("the app's menu bar could not be read.") }

        var opened: [AXUIElement] = []
        var choseItem = false
        defer {
            if !choseItem {
                for menu in opened.reversed() where ownsApp() {
                    _ = AXUIElementPerformAction(menu, kAXCancelAction as CFString)
                }
            }
        }
        func ready() -> Bool {
            canAct(ownsFocus: { ownsFocus(!opened.isEmpty) }, ownsApp: ownsApp) {
                !Task.isCancelled && ContinuousClock.now < deadline
            }
        }

        var parent = bar
        var choices: [Choice] = []
        for (depth, title) in path.titles.enumerated() {
            guard ready(), let item = match(title, in: parent, pid: pid, topLevel: depth == 0, until: deadline),
                  let submenu = submenu(of: item, pid: pid) else {
                return .notPressed("the menu item was missing, disabled, ambiguous, or unreadable.")
            }
            choices.append(Choice(parent: parent, element: item, title: title, topLevel: depth == 0, branch: submenu.first))
            if depth == path.titles.count - 1 {
                if submenu.isEmpty, ready(), refusal(shortcut(of: item), requiredShortcut: path.requiredShortcut,
                                                     allowing: commits) == leftToUser {
                    return .notPressed(leftToUser)
                }
                // Before the last checks, so whatever the caller reads here is followed by them and then the press.
                beforePress()
                guard submenu.isEmpty, supports(kAXPressAction, on: item),
                      let currentBar = WindowReader.element(app, kAXMenuBarAttribute), CFEqual(currentBar, bar),
                      choices.allSatisfy({ choice in
                          guard let current = match(choice.title, in: choice.parent, pid: pid, topLevel: choice.topLevel,
                                                    until: deadline), CFEqual(current, choice.element),
                                let branches = WindowMenu.submenu(of: current, pid: pid) else { return false }
                          if let branch = choice.branch {
                              return branches.count == 1 && CFEqual(branches[0], branch)
                                  && state(of: current, menu: branch) == .opened
                          }
                          return branches.isEmpty && mayChoose(shortcut(of: current), requiredShortcut: path.requiredShortcut,
                                                               allowing: commits)
                      }), ready() else {
                    // Why, for the log: which of the last checks did not hold, never a title.
                    let binding: String = switch shortcut(of: item) {
                    case .unbound: "unbound"
                    case .unreadable: "unreadable"
                    case .bound(let bound): mayChoose(.bound(bound), requiredShortcut: path.requiredShortcut, allowing: commits)
                        ? "allowed" : "refused"
                    }
                    NSLog("[WindowMenu] the menu item was not pressed: leaf=%d press=%d key=%@ levels=%d ready=%d", submenu.isEmpty ? 1 : 0,
                          supports(kAXPressAction, on: item) ? 1 : 0, binding, choices.count, ready() ? 1 : 0)
                    return .notPressed(pathChanged)
                }
                switch AXUIElementPerformAction(item, kAXPressAction as CFString) {
                case .success:
                    choseItem = true
                    return .pressed(direct: true)
                case .cannotComplete: return .unconfirmedAfterPress
                default: return .notPressed("the app did not choose the menu item.")
                }
            }
            guard submenu.count == 1, let branch = submenu.first else {
                return .notPressed("the submenu could not be read.")
            }
            let opener = depth == 0 ? kAXPressAction : kAXShowMenuAction
            guard state(of: item, menu: branch) == .closed, supports(opener, on: item),
                  supports(kAXCancelAction, on: branch), ready() else {
                return .notPressed("the submenu could not be opened safely.")
            }
            opened.append(branch)
            guard AXUIElementPerformAction(item, opener as CFString) == .success else {
                return .notPressed("the submenu did not open.")
            }
            let asked = ContinuousClock.now
            while ready(), state(of: item, menu: branch) != .opened, ContinuousClock.now < asked + openWait {
                try? await Task.sleep(for: .milliseconds(25))
            }
            guard ready(), state(of: item, menu: branch) == .opened else {
                // Why, for the log: what the item and its menu say, never a title.
                NSLog("[WindowMenu] the opened menu was not confirmed at depth %d after %d ms: %@ focus=%d app=%d", depth,
                      Int((ContinuousClock.now - asked) / .milliseconds(1)), probe(item, menu: branch),
                      ownsFocus(true) ? 1 : 0, ownsApp() ? 1 : 0)
                return .notPressed("the opened submenu could not be confirmed.")
            }
            parent = branch
        }
        return .notPressed("the path did not name a menu item.")
    }

    private static func supports(_ action: String, on element: AXUIElement) -> Bool {
        var actions: CFArray?
        return AXUIElementCopyActionNames(element, &actions) == .success && (actions as? [String])?.contains(action) == true
    }

    private static func menuBar(of app: AXUIElement, pid: pid_t) -> AXUIElement? {
        guard AXUIElementSetMessagingTimeout(app, WindowReader.keyMessagingTimeout) == .success,
              let bar = WindowReader.element(app, kAXMenuBarAttribute),
              WindowReader.safeComputerElement(bar, ownedBy: pid),
              WindowReader.string(bar, kAXRoleAttribute) == kAXMenuBarRole else { return nil }
        return bar
    }

    private static func shortcut(of item: AXUIElement) -> ShortcutRead {
        func read(_ name: String) -> (AXError, CFTypeRef?) {
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(item, name as CFString, &value)
            return (status, value)
        }
        func known(_ status: AXError) -> Bool {
            status == .success || status == .noValue || status == .attributeUnsupported
        }
        let (characterStatus, rawCharacter) = read(kAXMenuItemCmdCharAttribute)
        let (keyStatus, rawKey) = read(kAXMenuItemCmdVirtualKeyAttribute)
        let character = rawCharacter as? String
        let virtualKey = (rawKey as? NSNumber)?.intValue
        guard known(characterStatus), known(keyStatus),
              characterStatus != .success || character != nil,
              keyStatus != .success || virtualKey != nil else { return .unreadable }
        guard character?.isEmpty == false || (virtualKey ?? 0) > 0 else { return .unbound }
        let (modifiersStatus, rawModifiers) = read(kAXMenuItemCmdModifiersAttribute)
        guard modifiersStatus == .success, let number = rawModifiers as? NSNumber,
              let modifiers = UInt32(exactly: number.int64Value) else { return .unreadable }
        return .bound(WindowMenuShortcut(character: character, virtualKey: virtualKey, modifiers: modifiers))
    }

    /// What an item and its menu say of being open, for the log.
    private static func probe(_ item: AXUIElement, menu: AXUIElement) -> String {
        func flag(_ attribute: String) -> String {
            (WindowReader.attribute(item, attribute) as? NSNumber).map { $0.boolValue ? "1" : "0" } ?? "none"
        }
        let visible = (WindowReader.attribute(menu, kAXVisibleChildrenAttribute) as? [AXUIElement])?.count
        return "expanded=\(flag(kAXExpandedAttribute)) selected=\(flag(kAXSelectedAttribute)) "
            + "visible=\(visible.map(String.init) ?? "none") children=\(children(of: menu).map { String($0.count) } ?? "none")"
    }

    private static func state(of item: AXUIElement, menu: AXUIElement) -> MenuState {
        state(expanded: (WindowReader.attribute(item, kAXExpandedAttribute) as? NSNumber)?.boolValue,
              selected: (WindowReader.attribute(item, kAXSelectedAttribute) as? NSNumber)?.boolValue,
              visible: (WindowReader.attribute(menu, kAXVisibleChildrenAttribute) as? [AXUIElement])?.count,
              children: children(of: menu)?.count)
    }

    /// Whether a menu is open, from what its item and it say: the item expanded, or its items visible while the item
    /// is selected or says nothing of being expanded. On macOS 26.5 an opened menu's item keeps `expanded` false and
    /// is selected (measured on a signed build, 2026-12-03: expanded=0 selected=1 visible=9): by `expanded` alone no
    /// menu of a live app was ever seen open.
    static func state(expanded: Bool?, selected: Bool?, visible: Int?, children: Int?) -> MenuState {
        if expanded == true { return .opened }
        if let visible, visible > 0 { return expanded == false && selected != true ? .unknown : .opened }
        if expanded == false { return .closed }
        if visible == 0, let children, children > 0 { return .closed }
        return .unknown
    }

    private static func children(of parent: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(parent, kAXChildrenAttribute as CFString, &value) {
        case .success: return value as? [AXUIElement]
        case .noValue, .attributeUnsupported: return []
        default: return nil
        }
    }

    private static func submenu(of item: AXUIElement, pid: pid_t) -> [AXUIElement]? {
        guard let children = children(of: item), children.count <= 24 else { return nil }
        var menus: [AXUIElement] = []
        for element in children {
            guard WindowReader.safeComputerElement(element, ownedBy: pid),
                  let role = WindowReader.string(element, kAXRoleAttribute) else { return nil }
            if role == kAXMenuRole { menus.append(element) }
        }
        return menus
    }

    private static func match(_ title: String, in parent: AXUIElement, pid: pid_t, topLevel: Bool,
                              until deadline: ContinuousClock.Instant) -> AXUIElement? {
        let visible = topLevel ? nil : WindowReader.attribute(parent, kAXVisibleChildrenAttribute) as? [AXUIElement]
        guard let children = visible ?? children(of: parent), children.count <= 160 else { return nil }
        let expectedRole = topLevel ? kAXMenuBarItemRole : kAXMenuItemRole
        var skipSystemMenu = topLevel
        var candidates: [AXUIElement] = []
        var properties: [(title: String?, enabled: Bool)] = []
        for item in children {
            guard ContinuousClock.now < deadline, !Task.isCancelled,
                  AXUIElementSetMessagingTimeout(item, WindowReader.keyMessagingTimeout) == .success,
                  let role = WindowReader.string(item, kAXRoleAttribute) else { return nil }
            guard role == expectedRole else { continue }
            // The first menu bar item is the system menu, outside this app's controls.
            if skipSystemMenu {
                skipSystemMenu = false
                continue
            }
            guard WindowReader.safeComputerElement(item, ownedBy: pid) else { return nil }
            let hidden = (WindowReader.attribute(item, kAXHiddenAttribute) as? NSNumber)?.boolValue
            if hidden == true { continue }
            if !topLevel, visible == nil, hidden == nil { return nil }
            var raw: CFTypeRef?
            let label: String?
            switch AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &raw) {
            case .success:
                guard let string = raw as? String else { return nil }
                label = WindowReader.menuTitle(string)
            case .noValue, .attributeUnsupported:
                label = nil
            default:
                return nil
            }
            let enabled = (WindowReader.attribute(item, kAXEnabledAttribute) as? NSNumber)?.boolValue == true
            candidates.append(item)
            properties.append((label, enabled))
        }
        guard let index = WindowMenuPath.uniqueEnabledIndex(title, in: properties) else { return nil }
        return candidates[index]
    }
}
