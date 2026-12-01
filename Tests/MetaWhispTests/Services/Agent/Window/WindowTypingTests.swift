import XCTest
@testable import MetaWhisp

/// ITER-084 — typing into the user's window is a transaction (review round 2): the field must still hold what the
/// brain read; a draft is added to at its end, never erased; what the field holds after is read back whole; a field
/// that does not read back as expected stops the errand — nothing restored, nothing retried.
@MainActor
final class WindowTypingTests: XCTestCase {
    /// A field's text and what was done to it.
    final class FakeField: WindowTypingHands {
        var text: String
        var caret: NSRange?
        var pasted: [String] = []
        /// Typed by the user between the look and the paste.
        var userTypes: String?
        /// What the app makes of a paste, when not the plain insertion.
        var mangle: ((String) -> String)?
        /// Typed by the user between the read and the paste's own check: the paste must not go.
        var editsBeforePaste: String?
        /// The paste is sent and the field never changes within the wait.
        var neverLands = false

        init(_ text: String) { self.text = text }

        func text(of handle: WindowHandle) async -> String? { text }

        func paste(_ part: String, at range: NSRange, into handle: WindowHandle, expecting before: String) async -> PasteOutcome {
            if let edit = editsBeforePaste { text += edit; editsBeforePaste = nil }
            guard text == before else { return .changed }
            caret = range
            pasted.append(part)
            if neverLands { return .sent(landed: false) }
            let inserted = mangle?(part) ?? part
            let current = text as NSString
            guard range.location + range.length <= current.length else { return .notSent }
            text = current.replacingCharacters(in: range, with: inserted)
            if let typed = userTypes { text += typed; userTypes = nil }
            return .sent(landed: true)
        }
    }

    private let handle = WindowHandle(element: nil, id: 1)

    /// Added to a draft: the caret at its end, only the new words pasted, the whole field read back.
    func testAnAppendAddsToTheDraftAtItsEnd() async {
        let field = FakeField("Hi Sam,\n")
        let result = await WindowTyping.type("Hi Sam,\nThanks — Friday works.", shownValue: "Hi Sam,\n", into: handle,
                                             hands: field)
        XCTAssertEqual(result, .typed(verifiedText: field.text))
        XCTAssertEqual(field.pasted, ["Thanks — Friday works."])
        XCTAssertEqual(field.caret, NSRange(location: 8, length: 0))
        XCTAssertEqual(field.text, "Hi Sam,\nThanks — Friday works.")
    }

    /// A field longer than what the eyes show: the shown part is a prefix; the new words still go at the real end.
    func testAnAppendToALongDraftGoesToItsRealEnd() async {
        let draft = String(repeating: "a", count: 5_000)
        let field = FakeField(draft)
        let shown = String(draft.prefix(WindowReader.maxWords))
        let result = await WindowTyping.type(shown + " end", shownValue: shown, into: handle, hands: field)
        XCTAssertEqual(result, .typed(verifiedText: field.text))
        XCTAssertEqual(field.pasted, [" end"])
        XCTAssertEqual(field.text, draft + " end")
    }

    /// Replaced: the whole field selected, the new text pasted.
    func testAReplaceSelectsTheWholeField() async {
        let field = FakeField("old words")
        let result = await WindowTyping.type("New reply.", shownValue: "old words", into: handle, hands: field)
        XCTAssertEqual(result, .typed(verifiedText: field.text))
        XCTAssertEqual(field.caret, NSRange(location: 0, length: 9))
        XCTAssertEqual(field.text, "New reply.")
    }

    /// The user typed in the field after the brain read it: nothing is written.
    func testAFieldTheUserChangedSinceTheLookIsNotWritten() async {
        let field = FakeField("Hi Sam, I")
        let result = await WindowTyping.type("Hi Sam,\nThanks.", shownValue: "Hi Sam,", into: handle, hands: field)
        XCTAssertEqual(result, .changedSinceRead)
        XCTAssertTrue(field.pasted.isEmpty)
        XCTAssertEqual(field.text, "Hi Sam, I")
    }

    /// The field does not read back as expected — the user typed during the paste, an app changed the words: the
    /// errand stops there; the field is left as it is, nothing restored, nothing retried.
    func testAFieldThatDoesNotReadBackStopsAndIsLeftAsItIs() async {
        let field = FakeField("")
        field.userTypes = "x"
        let result = await WindowTyping.type("Hello", shownValue: "", into: handle, hands: field)
        XCTAssertEqual(result, .unverified)
        XCTAssertEqual(field.pasted, ["Hello"], "pasted once, never again")
        XCTAssertEqual(field.text, "Hellox")
    }

    /// What a rich editor makes of line breaks and spaces is no mismatch: the words are compared as a person reads them.
    func testLineBreaksAndSpacesARichEditorRewritesStillReadBack() async {
        let field = FakeField("")
        field.mangle = { $0.replacingOccurrences(of: "\n", with: "\r\n").replacingOccurrences(of: " ", with: "\u{00A0}") }
        let result = await WindowTyping.type("Hi Sam,\nsee you.", shownValue: "", into: handle, hands: field)
        XCTAssertEqual(result, .typed(verifiedText: field.text))
    }

    /// Review: the user types in the field after it was read and before the paste's own check — nothing is pasted, and
    /// the errand is told the field changed.
    func testAFieldTheUserEditsRightBeforeThePasteIsNotWritten() async {
        let field = FakeField("abc")
        field.editsBeforePaste = "d"
        let result = await WindowTyping.type("New reply.", shownValue: "abc", into: handle, hands: field)
        XCTAssertEqual(result, .changedSinceRead)
        XCTAssertTrue(field.pasted.isEmpty)
        XCTAssertEqual(field.text, "abcd", "the user's edit stays")
    }

    /// Review: ⌘V went out and the field never changed within the wait — unverified, never retried.
    func testAPasteSentThatNeverLandsIsUnverified() async {
        let field = FakeField("")
        field.neverLands = true
        let result = await WindowTyping.type("Hello", shownValue: "", into: handle, hands: field)
        XCTAssertEqual(result, .unverified)
        XCTAssertEqual(field.pasted, ["Hello"])
    }

    /// Review: a replace of a field longer than the brain is shown would erase text it never saw — nothing written.
    func testAReplaceOfTextTheBrainWasNotShownWholeIsRefused() async {
        let long = String(repeating: "draft ", count: 300)
        let field = FakeField(long)
        let shown = String(long.prefix(WindowReader.maxWords))
        let result = await WindowTyping.type("Fixed.", shownValue: shown, into: handle, hands: field)
        XCTAssertEqual(result, .unseen)
        XCTAssertTrue(field.pasted.isEmpty)
        XCTAssertEqual(field.text, long)
    }

    /// Review 2: a change of spaces since the read is a change.
    func testAChangeOfSpacesSinceTheReadIsAChange() async {
        let field = FakeField("Hi Sam ")
        let result = await WindowTyping.type("Hi Sam\nThanks.", shownValue: "Hi Sam", into: handle, hands: field)
        XCTAssertEqual(result, .changedSinceRead)
        XCTAssertTrue(field.pasted.isEmpty)
    }

    /// Review 2: what the brain is shown is counted in characters, as it is cut: 600 emoji shown whole may be replaced.
    func testAReplaceCountsCharactersAsTheBrainSawThem() async {
        let emoji = String(repeating: "\u{1F600}", count: 600)
        let field = FakeField(emoji)
        let result = await WindowTyping.type("Replaced.", shownValue: emoji, into: handle, hands: field)
        XCTAssertEqual(result, .typed(verifiedText: field.text))
        XCTAssertEqual(field.text, "Replaced.")
    }

    /// A paste the app refused is no write: said, not retried.
    func testAPasteTheAppRefusedIsSaid() async {
        final class Refuses: WindowTypingHands {
            var pastes = 0
            func text(of handle: WindowHandle) async -> String? { "" }
            func paste(_ part: String, at range: NSRange, into handle: WindowHandle, expecting before: String) async
                -> PasteOutcome { pastes += 1; return .notSent }
        }
        let hands = Refuses()
        let result = await WindowTyping.type("Hello", shownValue: "", into: handle, hands: hands)
        XCTAssertEqual(result, .refused)
        XCTAssertEqual(hands.pastes, 1)
    }
}

/// ITER-084 — what commits in the user's window is the user's word (owner 2026-11-19): Enter, a press the risk check
/// rates irreversible, and a press on a control with no name are done only when the user's own words asked to send.
final class WindowRailsTests: XCTestCase {
    func testWhatCommitsIsDoneOnlyWhenTheUserAskedToSend() {
        XCTAssertEqual(WindowRails.press(named: "Send", irreversible: 0.9, mayCommit: false), .leaveToUser)
        XCTAssertEqual(WindowRails.press(named: "Send", irreversible: 0.9, mayCommit: true), .act)
        XCTAssertEqual(WindowRails.enter(mayCommit: false), .leaveToUser)
        XCTAssertEqual(WindowRails.enter(mayCommit: true), .act)
        XCTAssertEqual(WindowRails.press(named: "", irreversible: 0.0, mayCommit: false), .leaveToUser,
                       "an icon nothing names could be Send")
        XCTAssertEqual(WindowRails.press(named: "", irreversible: 0.0, mayCommit: true), .act)
    }

    /// What only opens or shows something is done at once — opening a reply sends nothing.
    func testWhatOnlyOpensIsDone() {
        XCTAssertEqual(WindowRails.press(named: "Reply", irreversible: 0.05, mayCommit: false), .act)
        XCTAssertEqual(WindowRails.press(named: "Reply", irreversible: AgentPolicy.irreversibleFrom, mayCommit: false),
                       .leaveToUser, "at the threshold it commits")
        XCTAssertEqual(WindowRails.press(named: "Reply", irreversible: nil, mayCommit: false), .leaveToUser,
                       "no answer from the risk check is no proof it only opens")
    }
}
