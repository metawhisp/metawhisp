import Foundation

/// TASK-46 — which call a window or a calendar event is: the call's room, as one key both can give.
///
/// "Google Meet" names every Meet room, so the app could not tell the call a recording holds from the next one, and
/// took the calendar's word that the next event's start was the next call (owner, 2026-12-07: a call still running was
/// cut at the next event's start). A room key answers it: `meet:<code>` for a Google Meet room, `zoom:<number>` for a
/// Zoom meeting in a browser. The window in front gives it from its address (or, unread, from a Meet code in its
/// title); an event gives it from the link in its url, location or notes. Only the key is kept, never the link.
///
/// A native call app has no room here: it is told apart by its microphone (`CallMicHolders`). Calls with no room at
/// all — Teams on the web, a huddle, a title-only call — get nil, and nothing is decided by a room for them.
@MainActor
enum CallIdentity {

    /// The room of the window in front. A browser's address decides when it was read; without it a Meet code in the
    /// title names the room (Arc shows the code alone).
    static func room(bundleID: String, pageURL: URL?, windowTitle: String) -> String? {
        guard BrowserIdentity.isBrowser(bundleID) else { return nil }
        if let pageURL { return room(of: pageURL) }
        let title = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let regex = SystemAudioCaptureService.meetRoomCodeRegex
        guard let match = regex.firstMatch(in: title, range: NSRange(title.startIndex..., in: title)),
              let range = Range(match.range, in: title) else { return nil }
        return "meet:\(title[range])"
    }

    /// Every room an event's url, location and notes link to. All are kept: an event moved to a new room may still
    /// carry the old link, and the room the user is in should match either.
    static func rooms(inLinks texts: [String?]) -> Set<String> {
        // Links are found the way the rest of the app finds them, so a link wrapped in Markdown or HTML, or glued to
        // a word, still counts (review S2-R2).
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        var keys = Set<String>()
        for text in texts.compactMap({ $0 }) {
            for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let url = match.url, ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                      let key = room(of: url) else { continue }
                keys.insert(key)
            }
        }
        return keys
    }

    /// Whether a call app's own window is where `room` is joined: a Zoom meeting in the Zoom app, which shows no
    /// address. A Meet room has no app of its own.
    nonisolated static func isJoined(_ room: String, inApp app: String) -> Bool {
        room.hasPrefix("zoom:") && app == "us.zoom.xos"
    }

    /// `meet:<code>` for a Meet room's address, `zoom:<number>` for a Zoom meeting's (`/j/<n>`, `/wc/<n>/…`,
    /// `/wc/join/<n>`); nil for any other page.
    static func room(of url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        if host == "meet.google.com" {
            guard SystemAudioCaptureService.isMeetRoom(url) else { return nil }
            return "meet:\(url.path.lowercased().split(separator: "/")[0])"
        }
        if host == "zoom.us" || host.hasSuffix(".zoom.us") {
            let parts = url.path.lowercased().split(separator: "/").map(String.init)
            guard let first = parts.first, first == "j" || first == "wc",
                  let number = parts.dropFirst().first(where: { !$0.isEmpty && $0.allSatisfy(\.isNumber) })
            else { return nil }
            return "zoom:\(number)"
        }
        return nil
    }
}
