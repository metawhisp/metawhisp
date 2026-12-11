import Carbon
import CoreGraphics
import Foundation

/// An encoded keystroke. The window action rules decide whether it may be sent.
struct WindowKeyStroke: Equatable, Sendable {
    let keyCode: CGKeyCode
    let flags: CGEventFlags
    let unicode: String?

    static let returnKey = WindowKeyStroke(keyCode: CGKeyCode(kVK_Return), flags: [], unicode: nil)

    private init(keyCode: CGKeyCode, flags: CGEventFlags, unicode: String?) {
        self.keyCode = keyCode
        self.flags = flags
        self.unicode = unicode
    }

    init?(_ chord: String) {
        let parts = chord.split(separator: "+", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        guard let key = parts.last else { return nil }
        var flags: CGEventFlags = []
        for name in parts.dropLast() {
            guard let modifier = Self.modifiers[name], !flags.contains(modifier) else { return nil }
            flags.insert(modifier)
        }
        if let position = Self.characters[key] {
            let character = flags.contains(.maskShift) ? position.shifted : key
            self.init(keyCode: CGKeyCode(position.code), flags: flags, unicode: character)
        } else if let code = Self.namedKeys[key] {
            self.init(keyCode: CGKeyCode(code), flags: flags, unicode: nil)
        } else {
            return nil
        }
    }

    /// Create a complete pair before posting either event. Retain the ANSI key code as well as the
    /// requested character, so apps reading either field see the expected shortcut in US and RU.
    func events(source: CGEventSource?) -> (down: CGEvent, up: CGEvent)? {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else { return nil }
        down.flags = flags
        up.flags = flags
        if let unicode {
            let units = Array(unicode.utf16)
            down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        }
        return (down, up)
    }

    private static let modifiers: [String: CGEventFlags] = [
        "shift": .maskShift, "control": .maskControl, "ctrl": .maskControl,
        "option": .maskAlternate, "alt": .maskAlternate, "opt": .maskAlternate,
        "command": .maskCommand, "cmd": .maskCommand,
    ]

    private static let characters: [String: (code: Int, shifted: String)] = [
        "a": (kVK_ANSI_A, "A"), "b": (kVK_ANSI_B, "B"), "c": (kVK_ANSI_C, "C"),
        "d": (kVK_ANSI_D, "D"), "e": (kVK_ANSI_E, "E"), "f": (kVK_ANSI_F, "F"),
        "g": (kVK_ANSI_G, "G"), "h": (kVK_ANSI_H, "H"), "i": (kVK_ANSI_I, "I"),
        "j": (kVK_ANSI_J, "J"), "k": (kVK_ANSI_K, "K"), "l": (kVK_ANSI_L, "L"),
        "m": (kVK_ANSI_M, "M"), "n": (kVK_ANSI_N, "N"), "o": (kVK_ANSI_O, "O"),
        "p": (kVK_ANSI_P, "P"), "q": (kVK_ANSI_Q, "Q"), "r": (kVK_ANSI_R, "R"),
        "s": (kVK_ANSI_S, "S"), "t": (kVK_ANSI_T, "T"), "u": (kVK_ANSI_U, "U"),
        "v": (kVK_ANSI_V, "V"), "w": (kVK_ANSI_W, "W"), "x": (kVK_ANSI_X, "X"),
        "y": (kVK_ANSI_Y, "Y"), "z": (kVK_ANSI_Z, "Z"),
        "0": (kVK_ANSI_0, ")"), "1": (kVK_ANSI_1, "!"), "2": (kVK_ANSI_2, "@"),
        "3": (kVK_ANSI_3, "#"), "4": (kVK_ANSI_4, "$"), "5": (kVK_ANSI_5, "%"),
        "6": (kVK_ANSI_6, "^"), "7": (kVK_ANSI_7, "&"), "8": (kVK_ANSI_8, "*"),
        "9": (kVK_ANSI_9, "("),
    ]

    private static let namedKeys: [String: Int] = [
        "space": kVK_Space, "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab,
        "escape": kVK_Escape, "esc": kVK_Escape, "left": kVK_LeftArrow, "right": kVK_RightArrow,
        "up": kVK_UpArrow, "down": kVK_DownArrow, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
        "home": kVK_Home, "end": kVK_End, "backspace": kVK_Delete, "delete": kVK_ForwardDelete,
    ]
}

struct WindowKeyFocus {
    let role: String
    let editable: Bool
    let protected: Bool
}

/// What the user's own words may open on the chord rail, once (TASK-3.3; owner, 2026-12-03): quitting the app the
/// errand is in, or closing its window; and saving its document (owner, 2026-12-09, after live run J12 saved unasked).
enum WindowCommit: Hashable, Sendable {
    case quit, close, save

    /// The chords that are this commit: an app's menu binds its item to one of them.
    var chords: [String] {
        switch self {
        case .quit: ["Cmd+Q"]
        case .close: ["Cmd+W", "Cmd+Shift+W"]
        case .save: ["Cmd+S"]
        }
    }

    /// A quit or a close ends or closes what it was chosen in; a save leaves the window where it was.
    var endsWhereChosen: Bool { self != .save }
}

enum WindowKeyRails {
    /// The commit a chord is, if the user's words can open it: ⌘Q quits; ⌘W and ⇧⌘W close. With any other modifier
    /// the same key is another act — log out, lock the screen, close all — and never opens.
    static func commit(of key: WindowKeyStroke) -> WindowCommit? {
        commit(code: Int(key.keyCode), shift: key.flags.contains(.maskShift),
               plainCommand: key.flags.subtracting(.maskShift) == .maskCommand)
    }

    private static func commit(code: Int, shift: Bool, plainCommand: Bool) -> WindowCommit? {
        guard plainCommand else { return nil }
        if code == kVK_ANSI_Q { return shift ? nil : .quit }
        if code == kVK_ANSI_S { return shift ? nil : .save }
        return code == kVK_ANSI_W ? .close : nil
    }

    private static let navigation: Set<Int> = [
        kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_PageUp, kVK_PageDown,
        kVK_Home, kVK_End, kVK_Escape, kVK_Tab,
    ]
    private static let playerRoles: Set<String> = ["AXWebArea", "AXGroup", "AXVideo", "AXLayoutArea"]
    private static let blockedCommandKeys: Set<Int> = [
        kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_S, kVK_ANSI_V, kVK_ANSI_X, kVK_ANSI_Z,
        kVK_Delete, kVK_ForwardDelete, kVK_Return,
    ]

    static func permitsMenuShortcut(_ key: WindowKeyStroke, allowing commits: Set<WindowCommit> = []) -> Bool {
        let code = Int(key.keyCode)
        if let commit = commit(of: key), commits.contains(commit) { return true }
        return key.flags.contains(.maskCommand) && !blockedCommandKeys.contains(code)
            && !(code == kVK_Escape && key.flags.contains(.maskAlternate))
    }

    /// Whether a menu item's own key equivalent is one this rail never posts in a chord: choosing that item by its
    /// path is the same act (quit, close, save, paste, cut, undo, delete, return, force quit), so it stays the user's
    /// too — but for the quit, the close or the save the user's own words asked for (`commits`, TASK-3.3).
    static func blocksMenuItem(_ binding: WindowMenuShortcut, allowing commits: Set<WindowCommit> = []) -> Bool {
        var codes: [Int] = binding.virtualKey.map { [$0] } ?? []
        switch binding.character {
        case "\r", "\n", "\u{3}": codes.append(kVK_Return)
        case "\u{8}", "\u{7F}": codes.append(kVK_Delete)
        case "\u{F728}": codes.append(kVK_ForwardDelete)
        case "\u{1B}": codes.append(kVK_Escape)
        case let character?: if let stroke = WindowKeyStroke(character) { codes.append(Int(stroke.keyCode)) }
        case nil: break
        }
        // The menu's own flags: 1 Shift, 2 Option, 4 Control, 8 no Command.
        let option = binding.modifiers & 2 != 0
        let shift = binding.modifiers & 1 != 0, plainCommand = binding.modifiers & ~1 == 0
        return codes.contains { code in
            if let commit = commit(code: code, shift: shift, plainCommand: plainCommand), commits.contains(commit) {
                return false
            }
            return blockedCommandKeys.contains(code) || (code == kVK_Escape && option)
        }
    }

    static func isPlayerShortcut(_ key: WindowKeyStroke) -> Bool {
        (key.flags.isEmpty && [kVK_ANSI_K, kVK_Space].contains(Int(key.keyCode)))
            || (key.keyCode == CGKeyCode(kVK_ANSI_N) && key.flags == .maskShift)
    }

    static func permits(_ key: WindowKeyStroke, focus: WindowKeyFocus, address: String?) -> Bool {
        guard !focus.protected, !focus.role.isEmpty else { return false }
        if navigation.contains(Int(key.keyCode)), key.flags.isEmpty { return true }
        if key.keyCode == CGKeyCode(kVK_Tab), key.flags == .maskShift { return true }
        guard isPlayerShortcut(key), !focus.editable, playerRoles.contains(focus.role),
              let address, let url = URLComponents(string: address), url.scheme?.lowercased() == "https",
              url.port == nil || url.port == 443, url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), host == "youtube.com" || host == "www.youtube.com" else { return false }
        return url.percentEncodedPath == "/watch"
    }
}
