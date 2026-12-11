import Carbon
import CoreGraphics
import XCTest
@testable import MetaWhisp

final class WindowKeyStrokeTests: XCTestCase {
    private func unicode(of event: CGEvent) -> String {
        var length = 0
        var units: [UniChar] = Array(repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
        return String(decoding: units.prefix(length), as: UTF16.self)
    }

    func testLetterShortcutsKeepThePhysicalKeyAndUnicodeInBothEvents() throws {
        for (command, code, character, flags): (String, Int, String, CGEventFlags) in [
            ("K", kVK_ANSI_K, "k", []),
            ("Shift+N", kVK_ANSI_N, "N", .maskShift),
        ] {
            let shortcut = try XCTUnwrap(WindowKeyStroke(command))
            let events = try XCTUnwrap(shortcut.events(source: nil))
            XCTAssertEqual(events.down.type, .keyDown)
            XCTAssertEqual(events.up.type, .keyUp)
            for event in [events.down, events.up] {
                XCTAssertEqual(event.getIntegerValueField(.keyboardEventKeycode), Int64(code))
                XCTAssertEqual(event.flags, flags)
                XCTAssertEqual(unicode(of: event), character)
            }
        }
    }

    func testSpaceAndEscapeUseTheirPhysicalCodesWithoutAnOverride() throws {
        for (command, code) in [("Space", kVK_Space), ("escape", kVK_Escape)] {
            let shortcut = try XCTUnwrap(WindowKeyStroke(command))
            XCTAssertNil(shortcut.unicode)
            let events = try XCTUnwrap(shortcut.events(source: nil))
            XCTAssertEqual(events.down.getIntegerValueField(.keyboardEventKeycode), Int64(code))
            XCTAssertEqual(events.up.getIntegerValueField(.keyboardEventKeycode), Int64(code))
        }
    }

    func testKeyboardRulesLeaveUnknownAndCommitActionsToTheUser() throws {
        let player = WindowKeyFocus(role: "AXWebArea", editable: false, protected: false)
        let field = WindowKeyFocus(role: "AXTextField", editable: true, protected: false)
        let button = WindowKeyFocus(role: "AXButton", editable: false, protected: false)
        let secure = WindowKeyFocus(role: "AXTextField", editable: true, protected: true)
        let video = "https://www.youtube.com/watch?v=fixture"
        for name in ["K", "Shift+N", "Space"] {
            let key = try XCTUnwrap(WindowKeyStroke(name))
            XCTAssertTrue(WindowKeyRails.permits(key, focus: player, address: video), name)
            XCTAssertFalse(WindowKeyRails.permits(key, focus: field, address: video), name)
            XCTAssertFalse(WindowKeyRails.permits(key, focus: player, address: "https://youtube.com.example.test/watch?v=x"), name)
        }
        XCTAssertFalse(WindowKeyRails.permits(try XCTUnwrap(WindowKeyStroke("Space")), focus: button, address: video))
        for name in ["Return", "Cmd+Q", "Cmd+W", "Cmd+Backspace", "Cmd+Ctrl+Q", "Cmd+Option+Escape", "J"] {
            XCTAssertFalse(WindowKeyRails.permits(try XCTUnwrap(WindowKeyStroke(name)), focus: player, address: video), name)
        }
        let tab = try XCTUnwrap(WindowKeyStroke("Shift+Tab"))
        XCTAssertTrue(WindowKeyRails.permits(tab, focus: field, address: video))
        XCTAssertFalse(WindowKeyRails.permits(tab, focus: secure, address: video))
    }

    func testInvalidOrMultipleStrokesAreNotParsedAsOne() {
        for invalid in ["", "K N", "cmd++K", "shift+SHIFT+N", "Cmd+", "unknown+n"] {
            XCTAssertNil(WindowKeyStroke(invalid), invalid)
        }
    }

    func testMenuShortcutsKeepSystemAndCommitChordsBlocked() throws {
        for chord in ["Cmd+Q", "Cmd+Shift+Q", "Ctrl+Cmd+Q", "Cmd+W", "Cmd+Delete", "Cmd+Backspace",
                      "Cmd+Option+Escape", "Cmd+Return", "Cmd+V", "Cmd+X", "Cmd+Z", "K", "Cmd+S", "Cmd+Shift+S",
                      "Cmd+Option+S"] {
            XCTAssertFalse(WindowKeyRails.permitsMenuShortcut(try XCTUnwrap(WindowKeyStroke(chord))), chord)
        }
        XCTAssertTrue(WindowKeyRails.permitsMenuShortcut(try XCTUnwrap(WindowKeyStroke("Cmd+F"))))
    }

    /// Owner, 2026-12-09 (live run J12): saving is the user's unless their words ask it. The words open plain ⌘S
    /// alone, by the shortcut and by the item bound to it; Save As, Duplicate and every other chord on S stay the user's.
    func testSaveOpensOnlyByTheWordsAndOnlyOnPlainCommandS() throws {
        let save = try XCTUnwrap(WindowKeyStroke("Cmd+S"))
        XCTAssertEqual(WindowKeyRails.commit(of: save), .save)
        XCTAssertTrue(WindowKeyRails.permitsMenuShortcut(save, allowing: [.save]))
        XCTAssertFalse(WindowKeyRails.permitsMenuShortcut(save, allowing: [.quit, .close]))
        for chord in ["Cmd+Shift+S", "Cmd+Option+S", "Ctrl+Cmd+S"] {
            let key = try XCTUnwrap(WindowKeyStroke(chord))
            XCTAssertNil(WindowKeyRails.commit(of: key), chord)
            XCTAssertFalse(WindowKeyRails.permitsMenuShortcut(key, allowing: [.save]), chord)
        }
        let item = WindowMenuShortcut(character: "S", virtualKey: nil, modifiers: 0)
        XCTAssertFalse(WindowMenu.mayChoose(.bound(item), requiredShortcut: nil))
        XCTAssertTrue(WindowMenu.mayChoose(.bound(item), requiredShortcut: nil, allowing: [.save]))
        XCTAssertTrue(WindowMenu.mayChoose(.bound(item), requiredShortcut: save, allowing: [.save]))
        XCTAssertFalse(WindowMenu.mayChoose(.bound(WindowMenuShortcut(character: "S", virtualKey: nil, modifiers: 1)),
                                            requiredShortcut: nil, allowing: [.save]), "Save As stays the user's")
    }

    /// Choosing a menu item by its path is the same act as its key equivalent: an item bound to a key the computer
    /// never posts in a chord (quit, close, paste, cut, undo, delete, return, force quit) is not chosen either,
    /// whatever the risk model said. Read structurally from the item's own binding, in any language.
    func testAMenuItemBoundToACommitKeyIsNotChosenByItsPath() throws {
        let blocked: [(String?, Int?, UInt32)] = [
            ("Q", nil, 0), ("W", nil, 0), ("w", nil, 1), ("W", nil, 2), ("V", nil, 0), ("X", nil, 0), ("Z", nil, 1),
            ("S", nil, 0), ("s", nil, 1), (nil, kVK_ANSI_S, 2),
            (nil, kVK_ANSI_Q, 0), (nil, kVK_Delete, 0), (nil, kVK_ForwardDelete, 8), (nil, kVK_Return, 0),
            ("\r", nil, 0), ("\u{3}", nil, 0), ("\u{8}", nil, 0), ("\u{7F}", nil, 0), (nil, kVK_Escape, 2),
        ]
        for (character, key, modifiers) in blocked {
            let binding = WindowMenuShortcut(character: character, virtualKey: key, modifiers: modifiers)
            XCTAssertFalse(WindowMenu.mayChoose(.bound(binding), requiredShortcut: nil),
                           "\(String(reflecting: character)) \(String(describing: key)) \(modifiers)")
        }
        XCTAssertFalse(WindowMenu.mayChoose(.unreadable, requiredShortcut: nil), "an unread binding is not proven safe")
        XCTAssertTrue(WindowMenu.mayChoose(.unbound, requiredShortcut: nil))
        XCTAssertTrue(WindowMenu.mayChoose(.bound(WindowMenuShortcut(character: "N", virtualKey: nil, modifiers: 0)),
                                           requiredShortcut: nil))
        XCTAssertTrue(WindowMenu.mayChoose(.bound(WindowMenuShortcut(character: nil, virtualKey: kVK_Escape, modifiers: 8)),
                                           requiredShortcut: nil), "plain Escape cancels")
        // A required shortcut still has to bind to the item, as before.
        let find = try XCTUnwrap(WindowKeyStroke("Cmd+F"))
        XCTAssertTrue(WindowMenu.mayChoose(.bound(WindowMenuShortcut(character: "F", virtualKey: nil, modifiers: 0)),
                                           requiredShortcut: find))
        XCTAssertFalse(WindowMenu.mayChoose(.bound(WindowMenuShortcut(character: "G", virtualKey: nil, modifiers: 0)),
                                            requiredShortcut: find))
        XCTAssertFalse(WindowMenu.mayChoose(.unbound, requiredShortcut: find))
    }

    /// TASK-3.3 — the user's words open exactly their own chord: quit is ⌘Q alone, close is ⌘W or ⇧⌘W. Lock screen,
    /// log out, close all, force quit, paste, cut, undo, delete and return stay shut whatever the words allow.
    func testTheUsersWordsOpenOnlyTheirOwnChord() throws {
        func permits(_ chord: String, _ commits: Set<WindowCommit>) throws -> Bool {
            WindowKeyRails.permitsMenuShortcut(try XCTUnwrap(WindowKeyStroke(chord)), allowing: commits)
        }
        XCTAssertTrue(try permits("Cmd+Q", [.quit]))
        XCTAssertTrue(try permits("Cmd+W", [.close]))
        XCTAssertTrue(try permits("Cmd+Shift+W", [.close]))
        XCTAssertFalse(try permits("Cmd+Q", [.close]))
        XCTAssertFalse(try permits("Cmd+W", [.quit]))
        for chord in ["Cmd+Shift+Q", "Ctrl+Cmd+Q", "Cmd+Option+Q", "Cmd+Option+W", "Ctrl+Cmd+W", "Cmd+Option+Escape",
                      "Cmd+Delete", "Cmd+Backspace", "Cmd+Return", "Cmd+V", "Cmd+X", "Cmd+Z", "Q", "W"] {
            XCTAssertFalse(try permits(chord, [.quit, .close]), chord)
        }
        XCTAssertEqual(WindowKeyRails.commit(of: try XCTUnwrap(WindowKeyStroke("Cmd+Q"))), .quit)
        XCTAssertEqual(WindowKeyRails.commit(of: try XCTUnwrap(WindowKeyStroke("Cmd+W"))), .close)
        XCTAssertEqual(WindowKeyRails.commit(of: try XCTUnwrap(WindowKeyStroke("Cmd+Shift+W"))), .close)
        for chord in ["Cmd+Shift+Q", "Cmd+Option+W", "Cmd+F", "Q"] {
            XCTAssertNil(WindowKeyRails.commit(of: try XCTUnwrap(WindowKeyStroke(chord))), chord)
        }

        func chosen(_ character: String?, _ key: Int?, _ modifiers: UInt32, _ commits: Set<WindowCommit>,
                    required: String? = nil) throws -> Bool {
            WindowMenu.mayChoose(.bound(WindowMenuShortcut(character: character, virtualKey: key, modifiers: modifiers)),
                                 requiredShortcut: try required.map { try XCTUnwrap(WindowKeyStroke($0)) }, allowing: commits)
        }
        XCTAssertTrue(try chosen("Q", nil, 0, [.quit]))
        XCTAssertTrue(try chosen(nil, kVK_ANSI_Q, 0, [.quit]))
        XCTAssertTrue(try chosen("W", nil, 0, [.close]))
        XCTAssertTrue(try chosen("w", nil, 1, [.close]), "Close Window beside Close Tab")
        XCTAssertTrue(try chosen("Q", nil, 0, [.quit], required: "Cmd+Q"))
        XCTAssertFalse(try chosen("Q", nil, 0, [], required: "Cmd+Q"))
        XCTAssertFalse(try chosen("Q", nil, 0, [.close]))
        XCTAssertFalse(try chosen("W", nil, 0, [.quit]))
        // Shift-Q logs out, Option keeps windows or closes all, Control locks, no Command is another key.
        for modifiers: UInt32 in [1, 2, 4, 8] { XCTAssertFalse(try chosen("Q", nil, modifiers, [.quit, .close]), "Q \(modifiers)") }
        for modifiers: UInt32 in [2, 4, 8] { XCTAssertFalse(try chosen("W", nil, modifiers, [.quit, .close]), "W \(modifiers)") }
        for (character, key) in [("V", nil), ("X", nil), ("Z", nil), (nil, kVK_Delete), (nil, kVK_Return)] as [(String?, Int?)] {
            XCTAssertFalse(try chosen(character, key, 0, [.quit, .close]))
        }
        XCTAssertFalse(try chosen(nil, kVK_Escape, 2, [.quit, .close]), "force quit")
        XCTAssertFalse(WindowMenu.mayChoose(.unreadable, requiredShortcut: nil, allowing: [.quit, .close]))
    }

    func testAccessibilityShortcutRequiresTheSameKeyAndModifiers() throws {
        let find = try XCTUnwrap(WindowKeyStroke("Cmd+F"))
        XCTAssertTrue(WindowMenuShortcut(character: "F", virtualKey: nil, modifiers: 0).matches(find))
        XCTAssertTrue(WindowMenuShortcut(character: nil, virtualKey: kVK_ANSI_F, modifiers: 0).matches(find))
        XCTAssertFalse(WindowMenuShortcut(character: "G", virtualKey: kVK_ANSI_F, modifiers: 0).matches(find))
        XCTAssertFalse(WindowMenuShortcut(character: "f", virtualKey: nil, modifiers: 1).matches(find))
        XCTAssertFalse(WindowMenuShortcut(character: "f", virtualKey: nil, modifiers: 8).matches(find))
        XCTAssertFalse(WindowMenuShortcut(character: "f", virtualKey: nil, modifiers: 16).matches(find))
    }
}
