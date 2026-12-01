import CoreGraphics
import Foundation

struct WindowVisualControls: Sendable {
    let player: WindowVisualPlayback
    let webArea: UserWindowRef
    let button: Int
    let timeline: Int

    func matches(_ other: Self) -> Bool {
        webArea == other.webArea && button == other.button && timeline == other.timeline
            && player.isSamePlayer(as: other.player)
    }
}

/// What the screen read: the player the brain named, or the labels it chooses from.
enum WindowVisualSight: Sendable {
    case controls(WindowVisualControls)
    case labels([WindowVisualPlayback.Candidate])
}

/// OCR evidence alone names a candidate. The driver must also bind it to live native controls.
/// The code knows no word for Play or Pause in any language (owner, 2026-09-26): the brain names the control by the
/// exact text the screen shows, and the result is proven by structure — the same button's text changed after the
/// press and the one clock beside it advanced, with the same length.
struct WindowVisualPlayback: Sendable {
    /// A text beside exactly one clock: what the brain chooses the Play control from.
    struct Candidate: Equatable, Sendable {
        let label: String
        let clock: String
        let control: CGRect
    }

    enum Find: Sendable {
        /// The texts beside each one clock, for the brain to choose from.
        case labels
        /// The control whose whole visible text is what the brain named.
        case named(String)
        /// The control at the place of an earlier read, whatever it says now.
        case sameControl(WindowVisualPlayback)
    }

    let label: String
    let control: CGRect
    let timeline: CGRect
    let reading: WindowPlaybackReading

    private struct Text {
        let text: String
        let bounds: CGRect
        let confident: Bool
        let clock: WindowPlaybackReading?
    }

    static func candidates(_ blocks: [ScreenOCR.Block], window: CGRect, viewport: CGRect) -> [Candidate] {
        let texts = visible(blocks, window: window, viewport: viewport)
        return texts.compactMap { text in
            bound(text, in: texts, viewport: viewport).map { Candidate(label: $0.player.label, clock: $0.clock, control: text.bounds) }
        }
    }

    static func read(_ blocks: [ScreenOCR.Block], window: CGRect, viewport: CGRect, named name: String) -> Self? {
        let texts = visible(blocks, window: window, viewport: viewport)
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let named = texts.filter { $0.text.compare(wanted, options: .caseInsensitive) == .orderedSame }
        guard !wanted.isEmpty, named.count == 1, let control = named.first else { return nil }
        return bound(control, in: texts, viewport: viewport)?.player
    }

    static func read(_ blocks: [ScreenOCR.Block], window: CGRect, viewport: CGRect, at earlier: Self) -> Self? {
        let texts = visible(blocks, window: window, viewport: viewport)
        let there = texts.filter { $0.clock == nil && sameControlAfterLabelChange(earlier.control, $0.bounds) }
        guard there.count == 1, let control = there.first else { return nil }
        return bound(control, in: texts, viewport: viewport)?.player
    }

    func hasSameLabel(as other: Self) -> Bool { label.compare(other.label, options: .caseInsensitive) == .orderedSame }

    func isSamePlayer(as other: Self) -> Bool {
        let sameControl = hasSameLabel(as: other)
            ? Self.sameLocation(control, other.control)
            : Self.sameControlAfterLabelChange(control, other.control)
        return sameControl && Self.sameLocation(timeline, other.timeline) && reading.bounds == other.reading.bounds
    }

    private static func visible(_ blocks: [ScreenOCR.Block], window: CGRect, viewport: CGRect) -> [Text] {
        blocks.compactMap { block in
            guard let bounds = screenBounds(block, window: window), viewport.contains(bounds) else { return nil }
            let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return Text(text: text, bounds: bounds, confident: block.confidence.isFinite && (0.8...1).contains(block.confidence),
                        clock: WindowPlaybackReading.clock(text))
        }
    }

    /// A confident text that is no clock, with the one confident clock on its row beside it.
    private static func bound(_ control: Text, in texts: [Text], viewport: CGRect) -> (player: Self, clock: String)? {
        guard control.confident, control.clock == nil, !control.text.isEmpty else { return nil }
        let clocks = texts.filter { other in
            other.clock != nil && !control.bounds.intersects(other.bounds)
                && abs(control.bounds.midY - other.bounds.midY) <= max(control.bounds.height, other.bounds.height)
                && abs(control.bounds.midX - other.bounds.midX) <= min(240, viewport.width / 3)
        }
        guard clocks.count == 1, let clock = clocks.first, clock.confident, let reading = clock.clock else { return nil }
        return (Self(label: control.text, control: control.bounds, timeline: clock.bounds, reading: reading), clock.text)
    }

    private static func sameControlAfterLabelChange(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        // Play and Pause can be centered on the same button with different text widths.
        abs(lhs.midY - rhs.midY) <= 8
            && ((lhs.minX...lhs.maxX).contains(rhs.midX) || (rhs.minX...rhs.maxX).contains(lhs.midX))
    }

    private static func sameLocation(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.minX - rhs.minX) <= 8 && abs(lhs.midY - rhs.midY) <= 8
    }

    /// Bottom-left Vision coordinates to top-left logical window bounds.
    /// Adapted from macos-computer-use-kit `ocr.image_to_screen` (MIT, 2d40a8ee9c90).
    private static func screenBounds(_ block: ScreenOCR.Block, window: CGRect) -> CGRect? {
        guard !window.isEmpty, !window.isInfinite, [window.minX, window.minY, window.width, window.height].allSatisfy(\.isFinite),
              block.x.isFinite, block.y.isFinite, block.width.isFinite, block.height.isFinite,
              block.x >= 0, block.y >= 0, block.width > 0, block.height > 0,
              block.x + block.width <= 1, block.y + block.height <= 1 else { return nil }
        return CGRect(x: window.minX + block.x * window.width,
                      y: window.minY + (1 - block.y - block.height) * window.height,
                      width: block.width * window.width, height: block.height * window.height)
    }
}
