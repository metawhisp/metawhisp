import AppKit
import ApplicationServices

/// Stable AX attributes and a digest of the last readable value. Never built for a protected control.
struct WindowControlIdentity: Equatable, Sendable {
    let role: String
    let subrole: String?
    let title: String?
    let description: String?
    let identifier: String?
    let placeholder: String?
    let titleElement: String?
    let enabled: Bool
    var valueDigest: Data?
}

/// A control of the user's window as the hands reach it: its live element, or — in a test — a number of its own.
struct WindowHandle: @unchecked Sendable {
    let element: AXUIElement?
    let id: Int
    var identity: WindowControlIdentity? = nil
    var playbackRegion: UserWindowRef? = nil
}

/// What typing needs of the hands: a field's whole text, and a paste over a range of it.
@MainActor
protocol WindowTypingHands: AnyObject {
    /// The field's whole text now; nil when it cannot be read.
    func text(of handle: WindowHandle) async -> String?
    /// Selects `range` of the field's text (UTF-16) and pastes `part` over it — only while the field still holds
    /// `before`, checked right before the paste.
    func paste(_ part: String, at range: NSRange, into handle: WindowHandle, expecting before: String) async -> PasteOutcome
}

/// Typing into the user's window as a transaction (ITER-084, review round 2): the field must still hold what the
/// brain read; a text that begins with what it held is added at its real end — a long draft the eyes showed in part
/// included — any other replaces it all; the whole field is read back. A field that does not read back as expected
/// stops the errand where it is: nothing is restored over what may be the user's own typing, nothing retried.
enum WindowTyping {
    enum Result: Equatable {
        case typed(verifiedText: String)
        /// The field no longer holds what the brain read: nothing was written.
        case changedSinceRead
        /// The app did not take the paste.
        case refused
        /// The paste went in, and the field does not read back as expected.
        case unverified
        /// The field's text could not be read.
        case unreadable
        /// A replace would erase text of the field the brain was never shown: nothing was written.
        case unseen
    }

    /// How much of a field's text the brain is shown each step (`BrainPrompt.state` in a window).
    static let shownChars = 1_000

    /// `text`: the field's whole text as the brain wants it; `shownValue`: what the eyes showed it holding.
    static func type(_ text: String, shownValue: String, into handle: WindowHandle,
                     hands: any WindowTypingHands) async -> Result {
        guard let before = await hands.text(of: handle) else { return .unreadable }
        // The eyes show a field's first `WindowReader.maxWords` characters: what they showed must still begin it,
        // and all of it when it was shown whole.
        // Exactly: a change of spaces is a change too (review).
        let shownWhole = shownValue.count < WindowReader.maxWords
        guard shownWhole ? before == shownValue : before.hasPrefix(shownValue) else { return .changedSinceRead }
        let length = (before as NSString).length
        let appending = !shownValue.isEmpty && text.hasPrefix(shownValue) && text.count > shownValue.count
        let part = appending ? String(text.dropFirst(shownValue.count)) : text
        let range = appending ? NSRange(location: length, length: 0) : NSRange(location: 0, length: length)
        let expected = appending ? before + part : text
        // A replace erases the whole field: only one whose text the brain was shown whole (review: a typo fixed in
        // a long draft must not cut the rest of it).
        if !appending, before.count > shownChars { return .unseen }
        switch await hands.paste(part, at: range, into: handle, expecting: before) {
        case .notSent: return .refused
        case .changed: return .changedSinceRead
        case .sent(landed: false): return .unverified
        case .sent(landed: true):
            guard let after = await hands.text(of: handle) else { return .unverified }
            return same(after, expected) ? .typed(verifiedText: after) : .unverified
        }
    }

    /// Two texts as a person reads them: line breaks and spaces of any kind alike, the ends trimmed.
    static func same(_ a: String, _ b: String) -> Bool { normal(a) == normal(b) }

    private static func normal(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "\u{2028}", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// What commits in the user's window is the user's word (ITER-084, owner 2026-11-19): Enter in a field — a chat
/// sends with it — a press the risk check rates irreversible, and a press on a control nothing names are done only
/// when the user's own words asked to send. The rest — opening a reply, a menu, a tab — is done at once.
enum WindowRails {
    enum Decision: Equatable { case act, leaveToUser }

    static func press(named name: String, irreversible: Double?, mayCommit: Bool) -> Decision {
        guard !mayCommit else { return .act }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let irreversible,
              irreversible < AgentPolicy.irreversibleFrom else { return .leaveToUser }
        return .act
    }

    static func enter(mayCommit: Bool) -> Decision { mayCommit ? .act : .leaveToUser }
}
