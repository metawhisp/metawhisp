import ApplicationServices
import XCTest
@testable import MetaWhisp

/// Where the errand's own press or menu command landed, decided by the driver's rule with the app's answers given.
/// Live run J11 (2026-12-08): File > New opened TextEdit's Untitled window and the errand stopped; a quit or a close
/// chosen from the menu must keep its own path wherever the focus goes (review of the first fix, 2026-12-09).
final class WindowLandingTests: XCTestCase {
    private let pid: pid_t = 4_242
    private let origin = UserWindowRef(element: AXUIElementCreateApplication(101))
    private let opened = UserWindowRef(element: AXUIElementCreateApplication(102))
    private let other = UserWindowRef(element: AXUIElementCreateApplication(103))
    private let sheet = UserWindowRef(element: AXUIElementCreateApplication(104))
    private let originBounds = CGRect(x: 0, y: 0, width: 800, height: 600)
    private let openedBounds = CGRect(x: 30, y: 30, width: 800, height: 600)
    private let otherBounds = CGRect(x: 60, y: 60, width: 500, height: 400)

    private final class Listing: @unchecked Sendable {
        var answers: [[WindowInventory.Record]?]
        var asked = 0
        init(_ answers: [[WindowInventory.Record]?]) { self.answers = answers }
        func next() -> [WindowInventory.Record]? {
            defer { asked += 1 }
            return answers[min(asked, answers.count - 1)]
        }
    }

    /// The app's focus, read after read: an app moves it when it has acted, after the press returned.
    private final class Focuses: @unchecked Sendable {
        var answers: [AXWindowDriver.ComputerFocus?]
        var asked = 0
        init(_ answers: [AXWindowDriver.ComputerFocus?]) { self.answers = answers }
        func next() -> AXWindowDriver.ComputerFocus? {
            defer { asked += 1 }
            return answers[min(asked, answers.count - 1)]
        }
    }

    private func record(_ id: Int, _ bounds: CGRect) -> WindowInventory.Record {
        WindowInventory.Record(id: id, pid: pid, bounds: bounds, layer: 0, title: "")
    }

    private var before: [WindowInventory.Record] { [record(1, originBounds), record(3, otherBounds)] }

    private func readers(focuses: Focuses, listing: Listing) -> AXWindowDriver.LandingReaders {
        let known = [(origin, originBounds), (opened, openedBounds), (other, otherBounds)]
        return AXWindowDriver.LandingReaders(
            focus: { _ in focuses.next() },
            listed: { _ in listing.next() },
            bounds: { window in known.first(where: { $0.0 == window })?.1 },
            settle: .milliseconds(300), listWait: .milliseconds(400))
    }

    private func land(_ chosen: PressOutcome, commits: Set<WindowCommit> = [], focus: AXWindowDriver.ComputerFocus?,
                      focuses: Focuses? = nil, listing: Listing = Listing([nil]),
                      stillInApp: Bool = true) async -> PressOutcome {
        let target = WindowTarget(pid: pid, launched: nil, bundleID: "com.example.editor", app: "Editor", window: origin)
        var press = WindowPressOrigin(target: target, surface: WindowSurface(pid: pid, launched: nil, window: origin,
                                                                               app: "Editor"), startedAt: 0)
        press.commits = commits
        return await AXWindowDriver.afterMenuCommand(
            chosen, from: press, focus: AXWindowDriver.ComputerFocus(window: origin, surface: origin),
            records: before, bounds: originBounds, stillInApp: { stillInApp },
            readers: readers(focuses: focuses ?? Focuses([focus]), listing: listing))
    }

    private func landedWindow(_ outcome: PressOutcome) -> UserWindowRef? {
        guard case .pressed(let transition?, true) = outcome else { return nil }
        return transition.window
    }

    func testACommandThatOpensOneNewWindowLandsInIt() async {
        let listing = Listing([before + [record(2, openedBounds)]])
        let outcome = await land(.pressed(direct: true), focus: .init(window: opened, surface: opened), listing: listing)
        XCTAssertEqual(landedWindow(outcome), opened)
    }

    /// Live J11 rerun (2026-12-09): TextEdit's window server listed File > New's window 30–80 ms after the window took
    /// focus. The listing is watched for that same candidate until `listWait`, and no longer.
    func testTheWindowServerListingTheNewWindowLateIsWaitedForAndThenNoLonger() async {
        let late = Listing([before, before, before, before, before + [record(2, openedBounds)]])
        let landed = await land(.pressed(direct: true), focus: .init(window: opened, surface: opened), listing: late)
        XCTAssertEqual(landedWindow(landed), opened)
        let never = Listing([before])
        let began = ContinuousClock.now
        let unlisted = await land(.pressed(direct: true), focus: .init(window: opened, surface: opened), listing: never)
        XCTAssertEqual(unlisted, .unconfirmedAfterPress)
        XCTAssertGreaterThan(never.asked, 3)
        XCTAssertLessThan(ContinuousClock.now - began, .milliseconds(1_200), "the listing wait has a ceiling")
    }

    /// Live J11 rerun (2026-12-09): File > New's press returned at once and TextEdit focused the new window 410–435 ms
    /// later. Focus unchanged right after a press is not yet where it landed: it is watched until it moves.
    func testAWindowTheAppFocusesOnlyAfterThePressReturnedIsWaitedFor() async {
        let stayed = AXWindowDriver.ComputerFocus(window: origin, surface: origin)
        let moved = AXWindowDriver.ComputerFocus(window: opened, surface: opened)
        let focuses = Focuses([stayed, stayed, stayed, moved])
        let listing = Listing([before + [record(2, openedBounds)]])
        let outcome = await land(.pressed(direct: true), focus: nil, focuses: focuses, listing: listing)
        XCTAssertEqual(landedWindow(outcome), opened)
    }

    func testAWindowThatWasAlreadyListedIsNeverTakenForTheCommandsOwn() async {
        let listing = Listing([before + [record(2, openedBounds)]])
        let outcome = await land(.pressed(direct: true), focus: .init(window: other, surface: other), listing: listing)
        XCTAssertEqual(outcome, .unconfirmedAfterPress)
    }

    func testTwoNewWindowsAtTheSameBoundsAreUnconfirmed() async {
        let listing = Listing([before + [record(2, openedBounds), record(5, openedBounds)]])
        let outcome = await land(.pressed(direct: true), focus: .init(window: opened, surface: opened), listing: listing)
        XCTAssertEqual(outcome, .unconfirmedAfterPress)
    }

    func testASheetOfTheSameWindowLandsThereWithoutAListing() async {
        let listing = Listing([nil])
        let outcome = await land(.pressed(direct: true), focus: .init(window: origin, surface: sheet), listing: listing)
        XCTAssertEqual(landedWindow(outcome), sheet)
        XCTAssertEqual(listing.asked, 0)
    }

    /// Focus that stays through the whole watch is a plain press, and the watch ends at its ceiling.
    func testFocusThatStayedIsAPlainPress() async {
        let focuses = Focuses([.init(window: origin, surface: origin)])
        let began = ContinuousClock.now
        let outcome = await land(.pressed(direct: true), focus: nil, focuses: focuses)
        XCTAssertEqual(outcome, .pressed(direct: true))
        XCTAssertGreaterThan(focuses.asked, 2, "the focus is watched, not read once")
        XCTAssertLessThan(ContinuousClock.now - began, .milliseconds(1_200), "the watch has a ceiling")
    }

    func testLeavingTheAppIsUnconfirmed() async {
        let listing = Listing([before + [record(2, openedBounds)]])
        let outcome = await land(.pressed(direct: true), focus: .init(window: opened, surface: opened), listing: listing,
                                 stillInApp: false)
        XCTAssertEqual(outcome, .unconfirmedAfterPress)
    }

    /// A quit or a close ends or closes what it was chosen in: its own check tells how it went, never the landing.
    func testAQuitOrACloseKeepsItsOwnPathWhereverTheFocusGoes() async {
        for commit in [WindowCommit.quit, .close] {
            let gone = await land(.pressed(direct: true), commits: [commit], focus: nil)
            XCTAssertEqual(gone, .pressed(direct: true))
            let moved = await land(.pressed(direct: true), commits: [commit], focus: .init(window: other, surface: other),
                                   listing: Listing([before]))
            XCTAssertEqual(moved, .pressed(direct: true))
        }
    }

    /// A save the words asked for neither ends nor closes anything: where it landed is read as a press's is (a new
    /// document's Save sheet), and the app gone after it is never a plain press.
    func testASaveLandsByThePressRule() async {
        let sheeted = await land(.pressed(direct: true), commits: [.save], focus: .init(window: origin, surface: sheet))
        XCTAssertEqual(landedWindow(sheeted), sheet)
        let gone = await land(.pressed(direct: true), commits: [.save], focus: nil)
        XCTAssertEqual(gone, .unconfirmedAfterPress)
    }

    /// The same disappearance after an ordinary command is never taken for a plain press.
    func testTheSameDisappearanceAfterAnOrdinaryCommandIsUnconfirmed() async {
        let outcome = await land(.pressed(direct: true), focus: nil)
        XCTAssertEqual(outcome, .unconfirmedAfterPress)
    }

    func testACommandThatWasNotChosenPassesThroughUntouched() async {
        let refused = await land(.notPressed("the menu item could not be found."), focus: nil)
        XCTAssertEqual(refused, .notPressed("the menu item could not be found."))
        let unconfirmed = await land(.unconfirmedAfterPress, focus: .init(window: origin, surface: origin))
        XCTAssertEqual(unconfirmed, .unconfirmedAfterPress)
    }
}
