import AppKit
import XCTest
@testable import MetaWhisp

/// TASK-74 step 1 — the ⌘V of a dictation goes into the app it began in, at once when that app is already in front, and
/// never into another: ⌘V goes to whatever is in front, so the target is checked right before it is sent.
@MainActor
final class PasteTargetTests: XCTestCase {
    /// What the fake system was asked, and what it answers.
    private final class Desk {
        var front: NSRunningApplication?
        var keyWindow = false
        /// One of MetaWhisp's text fields holds the caret (only while a MetaWhisp window holds the keyboard).
        var caret = false
        var trusted = true
        var clipboardWrites = true
        var pasteWorks = true
        var activated: [pid_t] = []
        var waits: [Duration] = []
        var pastedInto: [pid_t?] = []
        var clipboard: [String] = []
        /// Runs during each wait: what the user or the system does meanwhile.
        var meanwhile: () -> Void = {}
        /// Activation brings the app to the front and takes the keyboard from MetaWhisp, unless set otherwise.
        var activationWorks = true
        var quit: Set<pid_t> = []
        /// The app that plays MetaWhisp itself.
        var metaWhispApp: NSRunningApplication? { didSet { metaWhisp = metaWhispApp?.processIdentifier } }
        private(set) var metaWhisp: pid_t?

        var system: TextInsertionService.System {
            var system = TextInsertionService.System()
            system.frontmost = { self.front }
            system.isMetaWhisp = { $0.processIdentifier == self.metaWhisp }
            system.metaWhisp = { self.metaWhispApp }
            system.metaWhispHasKeyWindow = { self.keyWindow }
            system.metaWhispHoldsCaret = { self.keyWindow && self.caret }
            system.trusted = { self.trusted }
            system.writeClipboard = { text in
                guard self.clipboardWrites else { return false }
                self.clipboard.append(text)
                return true
            }
            system.activate = { app in
                self.activated.append(app.processIdentifier)
                if self.activationWorks {
                    self.front = app
                    self.keyWindow = app.processIdentifier == self.metaWhisp
                }
            }
            system.isRunning = { !self.quit.contains($0.processIdentifier) }
            system.postPaste = {
                guard self.pasteWorks else { return false }
                // ⌘V lands where the keyboard is: a MetaWhisp window holding it, else the app in front.
                self.pastedInto.append(self.keyWindow && self.metaWhisp != nil ? self.metaWhisp : self.front?.processIdentifier)
                return true
            }
            system.wait = { duration in
                self.waits.append(duration)
                self.meanwhile()
            }
            return system
        }
    }

    /// Three running apps other than this test, each a distinct process.
    private func apps() throws -> (NSRunningApplication, NSRunningApplication, NSRunningApplication) {
        let others = NSWorkspace.shared.runningApplications.filter {
            $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && $0.bundleIdentifier != nil
                && $0.bundleIdentifier != Bundle.main.bundleIdentifier && !$0.isTerminated
        }
        guard others.count >= 3 else { throw XCTSkip("needs three running apps") }
        return (others[0], others[1], others[2])
    }

    /// An inserter whose dictation began in `target`.
    private func inserter(_ desk: Desk, target: NSRunningApplication) -> TextInsertionService {
        let inserter = TextInsertionService(system: desk.system)
        desk.front = target
        inserter.savePreviousApp()
        return inserter
    }

    func testAnAppInFrontWithNoMetaWhispKeyWindowIsPastedAtOnce() async throws {
        let (a, _, _) = try apps()
        let desk = Desk()
        let outcome = await inserter(desk, target: a).insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .autoPasted)
        XCTAssertEqual(desk.activated, [], "nothing to activate")
        XCTAssertEqual(desk.waits, [], "no activation wait")
        XCTAssertEqual(desk.pastedInto, [a.processIdentifier])
        XCTAssertEqual(desk.clipboard, ["hello"])
    }

    func testAMetaWhispKeyPanelForcesTheActivationWait() async throws {
        let (a, _, _) = try apps()
        let desk = Desk()
        let service = inserter(desk, target: a)
        desk.keyWindow = true   // the meeting question panel took the keyboard
        let outcome = await service.insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .autoPasted)
        XCTAssertEqual(desk.activated, [a.processIdentifier])
        XCTAssertEqual(desk.waits, [.milliseconds(200)])
    }

    func testAnAppBehindStillWaitsForItsActivation() async throws {
        let (a, b, _) = try apps()
        let desk = Desk()
        let service = inserter(desk, target: a)
        desk.front = b
        let outcome = await service.insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .autoPasted)
        XCTAssertEqual(desk.activated, [a.processIdentifier])
        XCTAssertEqual(desk.waits, [.milliseconds(200)])
        XCTAssertEqual(desk.pastedInto, [a.processIdentifier])
    }

    func testAnotherAppInFrontAtThePasteMomentGetsNoPaste() async throws {
        let (a, b, _) = try apps()
        let desk = Desk()
        let service = inserter(desk, target: a)
        desk.front = b
        desk.meanwhile = { desk.front = b }   // activated, then the user went to B during the wait
        let outcome = await service.insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .clipboardOnly)
        XCTAssertEqual(desk.pastedInto, [], "no ⌘V into B")
        XCTAssertEqual(desk.clipboard, ["hello"], "the text is on the clipboard")
    }

    func testANewRecordingDuringThePasteDoesNotRedirectIt() async throws {
        let (a, b, c) = try apps()
        let desk = Desk()
        let service = inserter(desk, target: a)
        desk.front = b
        desk.meanwhile = {
            // The next recording starts in C while this paste waits; then A comes to the front as activated.
            desk.front = c
            service.savePreviousApp()
            desk.front = a
        }
        let outcome = await service.insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .autoPasted)
        XCTAssertEqual(desk.activated, [a.processIdentifier])
        XCTAssertEqual(desk.pastedInto, [a.processIdentifier], "the paste went where this dictation began")
        XCTAssertEqual(service.previousApp?.processIdentifier, c.processIdentifier, "the next one will go to C")
    }

    func testAMetaWhispPanelTakingTheKeyboardDuringTheWaitGetsNoPaste() async throws {
        let (a, b, _) = try apps()
        let desk = Desk()
        let service = inserter(desk, target: a)
        desk.front = b
        desk.meanwhile = { desk.keyWindow = true }   // the meeting coach's question field was clicked during the wait
        let outcome = await service.insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .clipboardOnly)
        XCTAssertEqual(desk.pastedInto, [], "no ⌘V into the panel")
        XCTAssertEqual(desk.clipboard, ["hello"])
    }

    func testATargetThatQuitGetsNoPasteAndNothingElseDoes() async throws {
        let (a, b, _) = try apps()
        let desk = Desk()
        let service = inserter(desk, target: a)
        desk.quit = [a.processIdentifier]
        desk.front = b
        let outcome = await service.insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .clipboardOnly)
        XCTAssertEqual(desk.activated, [])
        XCTAssertEqual(desk.pastedInto, [], "no ⌘V into B, where the dictation did not begin")
        XCTAssertEqual(desk.clipboard, ["hello"])
    }

    func testNoKnownTargetGetsNoPaste() async throws {
        let (_, b, _) = try apps()
        let desk = Desk()
        desk.front = b
        let outcome = await TextInsertionService(system: desk.system).insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .clipboardOnly)
        XCTAssertEqual(desk.pastedInto, [])
        XCTAssertEqual(desk.clipboard, ["hello"])
    }

    // Final speed review, P1: every recording start replaces the target, so the last dictation's app is never pasted
    // into. Owner 2026-12-19: the text goes where the dictation began — MetaWhisp's own windows included.
    func testARecordingStartedInMetaWhispIsPastedIntoMetaWhisp() async throws {
        let (a, _, metaWhisp) = try apps()
        let desk = Desk()
        let inserter = inserter(desk, target: a)
        desk.metaWhispApp = metaWhisp
        desk.front = metaWhisp
        desk.keyWindow = true
        inserter.savePreviousApp()
        let outcome = await inserter.insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .autoPasted)
        XCTAssertEqual(desk.activated, [], "MetaWhisp is in front with its window taking the keyboard: no wait")
        XCTAssertEqual(desk.pastedInto, [metaWhisp.processIdentifier], "not into A, where the last dictation began")
    }

    func testARecordingStartedInMetaWhispComesBackToItAfterTheUserLeft() async throws {
        let (_, b, metaWhisp) = try apps()
        let desk = Desk()
        desk.metaWhispApp = metaWhisp
        let inserter = inserter(desk, target: metaWhisp)
        desk.front = b
        desk.keyWindow = false
        let outcome = await inserter.insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .autoPasted)
        XCTAssertEqual(desk.activated, [metaWhisp.processIdentifier])
        XCTAssertEqual(desk.pastedInto, [metaWhisp.processIdentifier], "not into B")
    }

    func testARecordingStartedInMetaWhispWithNoWindowTakingTheKeyboardGetsNoPaste() async throws {
        let (_, _, metaWhisp) = try apps()
        let desk = Desk()
        desk.metaWhispApp = metaWhisp
        desk.activationWorks = false
        let inserter = inserter(desk, target: metaWhisp)
        desk.keyWindow = false
        let outcome = await inserter.insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .clipboardOnly, "a ⌘V with no MetaWhisp window taking the keyboard lands nowhere known")
        XCTAssertEqual(desk.pastedInto, [])
        XCTAssertEqual(desk.clipboard, ["hello"])
    }

    // Full review round 2, P1: a MetaWhisp panel can hold the keyboard without coming to the front (the meeting
    // coach's question field); a dictation begun there is pasted there, not into the app in front.
    func testARecordingStartedInANonActivatingMetaWhispPanelIsPastedThere() async throws {
        let (a, _, metaWhisp) = try apps()
        let desk = Desk()
        desk.metaWhispApp = metaWhisp
        desk.front = a
        desk.keyWindow = true
        desk.caret = true
        let inserter = TextInsertionService(system: desk.system)
        inserter.savePreviousApp()
        let outcome = await inserter.insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .autoPasted)
        XCTAssertEqual(desk.activated, [], "A is not brought forward over the panel")
        XCTAssertEqual(desk.pastedInto, [metaWhisp.processIdentifier], "into the panel, not into A")
    }

    func testAPanelThatGaveUpTheKeyboardBeforeThePasteGetsNoPasteAndNorDoesTheAppInFront() async throws {
        let (a, _, metaWhisp) = try apps()
        let desk = Desk()
        desk.metaWhispApp = metaWhisp
        desk.front = a
        desk.keyWindow = true
        desk.caret = true
        desk.activationWorks = false
        let inserter = TextInsertionService(system: desk.system)
        inserter.savePreviousApp()
        desk.keyWindow = false
        let outcome = await inserter.insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .clipboardOnly)
        XCTAssertEqual(desk.pastedInto, [], "not into A, where the dictation did not begin")
        XCTAssertEqual(desk.clipboard, ["hello"])
    }

    // The menu-bar popover takes the keyboard without a text field: Record there starts a dictation meant for the app
    // behind it, as before the panel rule.
    func testRecordFromTheMenuBarPopoverStillPastesIntoTheAppBehindIt() async throws {
        let (a, _, metaWhisp) = try apps()
        let desk = Desk()
        desk.metaWhispApp = metaWhisp
        desk.front = a
        desk.keyWindow = true   // the popover is key, no text field in it holds the caret
        let inserter = TextInsertionService(system: desk.system)
        inserter.savePreviousApp()
        let outcome = await inserter.insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .autoPasted)
        XCTAssertEqual(desk.pastedInto, [a.processIdentifier], "into A, not into the popover")
    }

    // No app in front, but a MetaWhisp text field holds the caret: the user was typing there, so it is the target —
    // not the clipboard only (the nothing-in-front rule keeps a dictation out of the last dictation's app).
    func testWithNoAppInFrontAMetaWhispTextFieldHoldingTheCaretStillGetsThePaste() async throws {
        let (_, _, metaWhisp) = try apps()
        let desk = Desk()
        desk.metaWhispApp = metaWhisp
        desk.front = nil
        desk.keyWindow = true
        desk.caret = true
        let inserter = TextInsertionService(system: desk.system)
        inserter.savePreviousApp()
        let outcome = await inserter.insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .autoPasted)
        XCTAssertEqual(desk.activated, [])
        XCTAssertEqual(desk.pastedInto, [metaWhisp.processIdentifier])
    }

    func testARecordingStartedWithNoAppInFrontDoesNotPasteIntoTheLastDictationsApp() async throws {
        let (a, _, _) = try apps()
        let desk = Desk()
        let inserter = inserter(desk, target: a)
        desk.front = nil
        inserter.savePreviousApp()
        let outcome = await inserter.insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .clipboardOnly)
        XCTAssertEqual(desk.activated, [])
        XCTAssertEqual(desk.pastedInto, [])
    }

    func testTheNextRecordingStartedInAnotherAppPastesThere() async throws {
        let (a, b, _) = try apps()
        let desk = Desk()
        let inserter = inserter(desk, target: a)
        desk.front = b
        inserter.savePreviousApp()
        let outcome = await inserter.insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .autoPasted)
        XCTAssertEqual(desk.pastedInto, [b.processIdentifier])
    }

    func testAFailedPasteEventEndsAsClipboardOnly() async throws {
        let (a, _, _) = try apps()
        let desk = Desk()
        desk.pasteWorks = false
        let outcome = await inserter(desk, target: a).insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .clipboardOnly)
        XCTAssertEqual(desk.clipboard, ["hello"])
    }

    func testWithoutAccessibilityNothingIsPasted() async throws {
        let (a, _, _) = try apps()
        let desk = Desk()
        desk.trusted = false
        let outcome = await inserter(desk, target: a).insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .clipboardOnly)
        XCTAssertEqual(desk.pastedInto, [])
    }

    func testAClipboardThatCannotBeWrittenIsSaid() async throws {
        let (a, _, _) = try apps()
        let desk = Desk()
        desk.clipboardWrites = false
        let outcome = await inserter(desk, target: a).insertWhenSent(text: "hello")
        XCTAssertEqual(outcome, .clipboardFailed)
        XCTAssertEqual(desk.pastedInto, [])
    }
}
