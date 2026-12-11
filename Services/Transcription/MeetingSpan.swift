import CryptoKit
import Foundation

/// TASK-26 — where a piece of a meeting's audio sits: its meeting, and its start and end on the meeting's timeline, in
/// seconds from the recording's start (both channels' buffers start there). The Pro proxy counts a meeting by its
/// furthest end, once — both channels, the live passes, the final pass and retries together — and refuses audio longer
/// than the span it names.
///
/// A meeting call carries it as a task-local value (`current`), set around the engine call: the engines' signature
/// stays one for dictation and meetings, and only the cloud engine's proxy reads it.
struct MeetingSpan: Equatable, Sendable {
    let meeting: UUID
    let start: Double
    let end: Double

    @TaskLocal static var current: MeetingSpan?

    /// The server takes spans up to a day (its `MEETING_MAX_S`, 86,400 s), and manual recordings have no length cap
    /// (Codex span review, P1). A recording is named as a run of half-day meetings: a span is placed in the half day it
    /// starts in, so its end stays under a day whatever the recording's length, and nothing of a long one is refused.
    /// The first half day keeps the recording's own id.
    static let partSeconds = 43_200.0

    /// The span of the samples `[from, to)` on the meeting's timeline; nil without a meeting or without audio.
    static func of(meeting: UUID?, from: Int, to: Int, sampleRate: Double = 16_000) -> MeetingSpan? {
        guard let meeting, to > from, from >= 0 else { return nil }
        let start = Double(from) / sampleRate, end = Double(to) / sampleRate
        let part = Int(start / partSeconds)
        let offset = Double(part) * partSeconds
        return MeetingSpan(meeting: part == 0 ? meeting : id(of: meeting, part: part), start: start - offset, end: end - offset)
    }

    /// The shortest piece a cut may leave on its own: a second. The final pass skips a chunk under half a second as too
    /// short, so a cut leaving less would drop audio (Codex span review 3).
    static let minPieceSamples = 16_000

    /// Final-pass chunks cut where a half day ends (Codex span review 2): a chunk reaching across it would count its
    /// part past that end, and the next part would count the same seconds again. A piece a cut leaves shorter than
    /// `minPieceSamples` joins its neighbour on the same side of the end — the piece before it, or the one after — so
    /// no piece is too short to transcribe and none reaches across; only a recording that ends within it sends its
    /// last fragment back across the end, where under a second may count twice. Every sample stays, in order.
    static func cutAtParts(_ chunks: [[Float]], partSamples: Int = Int(partSeconds * 16_000),
                           minPieceSamples: Int = minPieceSamples) -> [[Float]] {
        struct Piece { var samples: [Float]; var endsAtCut = false; var startsAtCut = false }
        var pieces: [Piece] = []
        var at = 0
        for chunk in chunks {
            var rest = chunk[...]
            var startsAtCut = false
            while true {
                let boundary = (at / partSamples + 1) * partSamples
                guard boundary < at + rest.count else { break }
                pieces.append(Piece(samples: Array(rest.prefix(boundary - at)), endsAtCut: true, startsAtCut: startsAtCut))
                rest = rest.dropFirst(boundary - at)
                at = boundary
                startsAtCut = true
            }
            if !rest.isEmpty { pieces.append(Piece(samples: Array(rest), startsAtCut: startsAtCut)) }
            at += rest.count
        }
        var cut: [[Float]] = []
        var carried: [Float] = []
        for (index, piece) in pieces.enumerated() {
            let samples = carried + piece.samples
            carried = []
            let short = samples.count < minPieceSamples
            if short, piece.endsAtCut, !cut.isEmpty {
                cut[cut.count - 1] += samples           // before the end: into the piece before it
            } else if short, piece.startsAtCut, index + 1 < pieces.count {
                carried = samples                       // after the end: into the piece after it
            } else if short, piece.startsAtCut, !cut.isEmpty {
                cut[cut.count - 1] += samples           // the recording ends within it: back across the end
            } else {
                cut.append(samples)
            }
        }
        return cut
    }

    /// A later half day's id: the same for the same recording and half day, every time.
    private static func id(of meeting: UUID, part: Int) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("\(meeting.uuidString)#\(part)".utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50   // version 5 layout
        bytes[8] = (bytes[8] & 0x3F) | 0x80   // RFC 4122 variant
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
