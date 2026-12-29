import Foundation

/// One saved piece of a call's transcript, as `read_conversation` reads it (TASK-57). A meeting's text keeps its
/// `Me: ` / `Them: ` lines as stored; no per-line times exist, only the part's recording interval or its save time.
public struct TranscriptPart: Equatable, Sendable {
    public var text: String
    public var recordedFrom: Date?
    public var recordedUntil: Date?
    public var savedAt: Date

    public init(text: String, recordedFrom: Date?, recordedUntil: Date?, savedAt: Date) {
        self.text = text
        self.recordedFrom = recordedFrom
        self.recordedUntil = recordedUntil
        self.savedAt = savedAt
    }
}

/// A slice of a transcript: characters `start ..< end` of `total` (zero-based, half-open, Swift `Character`s).
public struct TranscriptPage: Equatable, Sendable {
    public let text: String
    public let start: Int
    public let end: Int
    public let total: Int
    public var isLast: Bool { end == total }
}

/// FEAT-0006 §6, TASK-57 — the text agents page over and how it is cut. Pages read the transcript as it is now: a
/// part deleted between two reads changes `total`, and the agent starts again.
public enum TrackerTranscript {
    /// Half the owner's meetings fit one default page (median 9,828 characters, max 120,019 on 2026-12-10).
    public static let defaultLimit = 20_000
    public static let minLimit = 1_000
    public static let maxLimit = 60_000
    /// Far above any transcript, and exact as a `Double`, so the argument reader converts it safely.
    public static let maxOffset = 10_000_000

    /// The parts in the order given, each under its time line, blank parts left out, a blank line between parts.
    public static func text(_ parts: [TranscriptPart]) -> String {
        parts.compactMap { part in
            let words = part.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return words.isEmpty ? nil : "[\(timeLine(part))]\n\(words)"
        }.joined(separator: "\n\n")
    }

    /// The most UTF-8 bytes of transcript one page carries (release critic RC-5). A `Character` is a grapheme cluster
    /// with no size limit, so `limit` alone never bounded an answer: 19,000 characters of combining marks weighed
    /// 11.4 MB and the client refused the line. JSON writes at most 6 bytes per text byte (`\u001F`), so a full page
    /// stays far inside `TrackerWire.maxAnswerBytes`; 60,000 single-scalar characters (4 bytes each at most) never
    /// reach it.
    public static let maxPageBytes = TrackerWire.maxAnswerBytes / 16

    /// Characters from `offset`, at most `limit` and at most `maxPageBytes`, ending after the last line break in that
    /// window, else after the last space, else at the window's end; the rest of the text when it fits. Never empty,
    /// never trimmed, so following `end` page by page rebuilds the text exactly. A single character larger than
    /// `maxPageBytes` is refused by its offset, naming the offset to read on from.
    public static func page(_ text: String, offset: Int, limit: Int) throws -> TranscriptPage {
        let chars = Array(text)
        guard offset >= 0, offset < chars.count else {
            throw TrackerFailure.validation("offset \(offset) is past the end: the transcript has \(chars.count) "
                                            + "characters now. Start again from offset 0.")
        }
        let cap = min(offset + max(limit, 1), chars.count)
        var window = offset, bytes = 0
        while window < cap, bytes + chars[window].utf8.count <= maxPageBytes {
            bytes += chars[window].utf8.count
            window += 1
        }
        guard window > offset else {
            throw TrackerFailure.validation("The character at offset \(offset) is \(chars[offset].utf8.count) bytes, "
                + "more than one page carries (\(maxPageBytes)), so it cannot be sent. "
                + (offset + 1 < chars.count ? "Read on from offset \(offset + 1)."
                                            : "It is the last character: the transcript ends there."))
        }
        var end = window
        if window < chars.count {
            let range = offset ..< window
            if let i = range.last(where: { chars[$0].isNewline }) {
                end = i + 1
            } else if let i = range.last(where: { chars[$0].isWhitespace }) {
                end = i + 1
            }
        }
        return TranscriptPage(text: String(chars[offset ..< end]), start: offset, end: end, total: chars.count)
    }

    /// `2026-11-18 11:06–11:33 UTC`, both days when the recording crosses midnight, `Saved …` when only the save
    /// time is known (it can be minutes after the recording stopped).
    private static func timeLine(_ part: TranscriptPart) -> String {
        guard let from = part.recordedFrom else { return "Saved " + TrackerFormat.timestamp(part.savedAt) }
        guard let until = part.recordedUntil, until > from else { return TrackerFormat.timestamp(from) }
        let start = TrackerFormat.timestamp(from).dropLast(" UTC".count)
        if TrackerFormat.day(from) == TrackerFormat.day(until) {
            return "\(start)–\(clock(until)) UTC"
        }
        return "\(start) – \(TrackerFormat.timestamp(until))"
    }

    private static func clock(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
}
