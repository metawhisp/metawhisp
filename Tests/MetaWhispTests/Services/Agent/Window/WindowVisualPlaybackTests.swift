import CoreGraphics
import XCTest
@testable import MetaWhisp

final class WindowVisualPlaybackTests: XCTestCase {
    private let window = CGRect(x: -1200, y: -90, width: 1000, height: 800)

    private func block(_ text: String, x: Double = 0.15, y: Double = 0.2,
                       width: Double = 0.06, confidence: Double = 0.97) -> ScreenOCR.Block {
        ScreenOCR.Block(text: text, x: x, y: y, width: width, height: 0.035, confidence: confidence)
    }

    private func read(_ blocks: [ScreenOCR.Block], named label: String = "Play",
                      viewport: CGRect? = nil) -> WindowVisualPlayback? {
        WindowVisualPlayback.read(blocks, window: window, viewport: viewport ?? window, named: label)
    }

    private func read(_ blocks: [ScreenOCR.Block], at earlier: WindowVisualPlayback) -> WindowVisualPlayback? {
        WindowVisualPlayback.read(blocks, window: window, viewport: window, at: earlier)
    }

    func testReadingConvertsBottomOriginIntoAWindowOnTheLeftMonitor() throws {
        let player = try XCTUnwrap(read([block("Play"), block("0:03 / 2:30", x: 0.23, width: 0.12)]))
        XCTAssertEqual(player.label, "Play")
        XCTAssertEqual(player.control.midX, -1020, accuracy: 0.001)
        XCTAssertEqual(player.control.midY, 536, accuracy: 0.001)
        XCTAssertEqual(player.reading.position, 3)
        XCTAssertEqual(player.reading.bounds, 0...150)
    }

    func testUnrelatedClockAmbiguousControlsOutsideViewportAndUncertainTextAreRejected() {
        let play = block("Play")
        let clock = block("0:03 / 2:30", x: 0.23, width: 0.12)
        XCTAssertNil(read([play, block("0:03 / 2:30", x: 0.23, y: 0.68)]))
        XCTAssertNil(read([play, clock, block("Play", x: 0.53), block("0:00 / 2:00", x: 0.61)]))
        XCTAssertNil(read([play, clock], viewport: CGRect(x: -900, y: -90, width: 690, height: 800)))
        XCTAssertNil(read([block("Play", confidence: 0.3), clock]))
        XCTAssertNil(read([block("Play", x: -.infinity), clock]))
        XCTAssertNil(read([block("Display"), clock]), "the whole visible text is the label, never a part of it")
    }

    /// Owner, 2026-09-26: any language works and the code holds no words. The code knows no word for Play: the
    /// brain names the control by the text the screen shows, in whatever language the player is in.
    func testTheControlIsTheTextTheBrainNamedInAnyLanguage() throws {
        let blocks = [block("再生"), block("0:03 / 2:30", x: 0.23, width: 0.12)]
        XCTAssertEqual(try XCTUnwrap(read(blocks, named: "再生")).reading.position, 3)
        XCTAssertNil(read(blocks, named: "Play"))
        XCTAssertNil(read(blocks, named: "0:03 / 2:30"), "a clock is never the control")
        XCTAssertNil(read(blocks, named: " "))
        XCTAssertEqual(read([block("PLAY"), block("0:03 / 2:30", x: 0.23, width: 0.12)], named: "play")?.label, "PLAY")
    }

    /// What the brain chooses from: each confident text beside exactly one clock, with that clock. Nothing on
    /// another row, nothing beside two clocks, no clock itself, nothing uncertain.
    func testTheLabelsBesideOneClockAreListedForTheBrain() {
        let listed = WindowVisualPlayback.candidates([
            block("再生"), block("0:03 / 2:30", x: 0.23, width: 0.12), block("音量", x: 0.37, width: 0.04),
            block("森の動画", y: 0.7), block("字幕", x: 0.30, y: 0.2, width: 0.02, confidence: 0.4),
        ], window: window, viewport: window)
        XCTAssertEqual(listed.map(\.label), ["再生", "音量"])
        XCTAssertEqual(listed.map(\.clock), ["0:03 / 2:30", "0:03 / 2:30"])
        let twoClocks = WindowVisualPlayback.candidates([
            block("再生"), block("0:03 / 2:30", x: 0.23, width: 0.12), block("0:01 / 0:15", x: 0.03, width: 0.1),
        ], window: window, viewport: window)
        XCTAssertEqual(twoClocks.map(\.label), [])
    }

    /// After Play the same button may show other text of another width: it is read at its place, whatever it says.
    func testCenteredLabelsCanChangeWidthWithinTheSameButton() throws {
        let clock = block("0:03 / 2:30", x: 0.25)
        let before = try XCTUnwrap(read([block("Reproducir", x: 0.1, width: 0.15), clock], named: "Reproducir"))
        let after = try XCTUnwrap(read([block("Pausa", x: 0.15, width: 0.05), clock], at: before))
        XCTAssertEqual(after.label, "Pausa")
        XCTAssertTrue(after.isSamePlayer(as: before))
        XCTAssertNil(read([block("Pausa", x: 0.07, width: 0.04), clock], at: before), "a text off the button is not it")
    }

    /// The same player: the control at its place and the clock of the same length at its place. Another video's
    /// clock — an ad of its own length included — is not the selected video's time.
    func testTransportAndTimeMustStayWithTheSamePlayer() throws {
        let before = try XCTUnwrap(read([block("Reproducir"), block("0:03 / 2:30", x: 0.23)], named: "Reproducir"))
        let playing = try XCTUnwrap(read([block("Pausa"), block("0:04 / 2:30", x: 0.23)], at: before))
        XCTAssertTrue(playing.isSamePlayer(as: before))
        XCTAssertNil(read([block("Pause", x: 0.45), block("0:08 / 2:30", x: 0.53)], at: before))
        let newDuration = try XCTUnwrap(read([block("Pause"), block("0:04 / 0:15", x: 0.23)], at: before))
        XCTAssertFalse(newDuration.isSamePlayer(as: before))
    }
}
