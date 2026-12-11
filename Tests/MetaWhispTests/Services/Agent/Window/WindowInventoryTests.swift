import CoreGraphics
import XCTest
@testable import MetaWhisp

final class WindowInventoryTests: XCTestCase {
    private let focusedBounds = CGRect(x: 30, y: 75, width: 650, height: 470)

    private func row(_ id: Int, pid: Int32, bounds: CGRect, title: String? = nil,
                     layer: Int = 0, onScreen: Bool = true) -> [String: Any] {
        var window: [String: Any] = [
            kCGWindowNumber as String: id,
            kCGWindowOwnerPID as String: pid,
            kCGWindowBounds as String: bounds.dictionaryRepresentation,
            kCGWindowLayer as String: layer,
            kCGWindowIsOnscreen as String: onScreen,
        ]
        window[kCGWindowName as String] = title
        return window
    }

    func testListsWindowsThatAccessibilityDoesNotReturn() {
        let rows = [row(21, pid: 15, bounds: focusedBounds),
                    row(22, pid: 16, bounds: focusedBounds, title: "Groceries", onScreen: false),
                    row(23, pid: 16, bounds: focusedBounds, layer: 25),
                    row(24, pid: 17, bounds: focusedBounds, title: "Unlisted app")]
        let windows = WindowInventory.entries(in: rows, apps: [15: "Browser", 16: "Notes"],
                                              focused: (pid: 15, bounds: focusedBounds, title: "Player")).map(\.display)
        XCTAssertEqual(windows, [BrainWindow(id: 21, app: "Browser", title: "Player", current: true),
                                 BrainWindow(id: 22, app: "Notes", title: "Groceries", current: false, onScreen: false)])
    }

    func testIdentifiesTheMonitorOfASecondaryWindowWithoutFollowingFocus() {
        let primary = ActiveAppCaptureFilter.DisplayRef(id: 77, frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let secondary = ActiveAppCaptureFilter.DisplayRef(id: 22, frame: CGRect(x: -1280, y: -100, width: 1280, height: 800))
        let browserBounds = CGRect(x: -1000, y: -70, width: 930, height: 580)
        let rows = [row(21, pid: 15, bounds: focusedBounds),
                    row(22, pid: 16, bounds: browserBounds, title: "Recorded talk"),
                    row(23, pid: 16, bounds: browserBounds, title: "Minimized", onScreen: false),
                    row(24, pid: 16, bounds: CGRect(x: -500, y: 0, width: 1_000, height: 400))]
        let windows = WindowInventory.entries(in: rows, apps: [15: "Notes", 16: "Browser"],
                                              focused: (pid: 15, bounds: focusedBounds, title: "Notes"),
                                              displays: [primary, secondary]).map(\.display)

        XCTAssertEqual(windows.map(\.monitorIndex), [1, 2, nil, nil])
        XCTAssertEqual(windows.filter(\.current).map(\.id), [21])
    }

    func testEqualBoundsWithinOneAppDoNotIdentifyTheFrontWindow() {
        let rows = [row(21, pid: 15, bounds: focusedBounds), row(22, pid: 15, bounds: focusedBounds),
                    row(23, pid: 16, bounds: focusedBounds)]
        let windows = WindowInventory.entries(in: rows, apps: [15: "Browser", 16: "Notes"],
                                              focused: (pid: 15, bounds: focusedBounds, title: "Player")).map(\.display)
        XCTAssertEqual(windows.map(\.id), [21, 22, 23])
        XCTAssertTrue(windows.allSatisfy { !$0.current && $0.title.isEmpty })
    }

    func testCoveringWindowsExcludeOnlyFullyTransparentWindows() {
        let covered = row(21, pid: 15, bounds: focusedBounds)
        var transparent = row(22, pid: 16, bounds: focusedBounds.offsetBy(dx: 40, dy: 0))
        transparent[kCGWindowAlpha as String] = 0.0
        XCTAssertEqual(WindowInventory.coveringBounds(in: [transparent, covered]), [focusedBounds])
    }

    func testKeepsAFocusedPanelWithoutListingUnrelatedOverlays() {
        let rows = [row(21, pid: 15, bounds: focusedBounds, layer: 3),
                    row(22, pid: 16, bounds: focusedBounds, layer: 3)]
        let windows = WindowInventory.entries(in: rows, apps: [15: "Editor", 16: "Notes"],
                                              focused: (pid: 15, bounds: focusedBounds, title: "Find")).map(\.display)
        XCTAssertEqual(windows, [BrainWindow(id: 21, app: "Editor", title: "Find", current: true)])
    }

    func testFocusRequiresTheObservedWindowNumberProcessAndBounds() throws {
        let original = row(21, pid: 15, bounds: focusedBounds, title: "Before")
        let entry = try XCTUnwrap(WindowInventory.entries(in: [original], apps: [15: "Editor"], focused: nil).first)
        XCTAssertEqual(entry.display.id, 21)
        XCTAssertTrue(WindowInventory.isCurrent(entry.record, in: [original]))
        XCTAssertFalse(WindowInventory.isCurrent(entry.record, in: [row(21, pid: 15, bounds: focusedBounds, title: "After")]))
        XCTAssertFalse(WindowInventory.isCurrent(entry.record, in: []))
        XCTAssertFalse(WindowInventory.isCurrent(entry.record, in: [row(22, pid: 15, bounds: focusedBounds)]))
        XCTAssertFalse(WindowInventory.isCurrent(entry.record, in: [row(21, pid: 16, bounds: focusedBounds)]))
        XCTAssertFalse(WindowInventory.isCurrent(entry.record, in: [
            row(21, pid: 15, bounds: focusedBounds.offsetBy(dx: 10, dy: 0))
        ]))
        XCTAssertFalse(WindowInventory.isCurrent(entry.record, in: [original, original]))
        XCTAssertFalse(WindowInventory.isCurrent(entry.record, in: [original, row(22, pid: 15, bounds: focusedBounds)]))
    }

    func testPointerDispatchRequiresTheObservedVisibleWindowAndAnInteriorPoint() throws {
        let secondMonitorBounds = CGRect(x: -1100, y: -80, width: 900, height: 600)
        let observation = row(37, pid: 15, bounds: secondMonitorBounds)
        let record = try XCTUnwrap(WindowInventory.records(in: [observation], ownedBy: 15).first)
        let point = CGPoint(x: -800, y: 130)
        XCTAssertTrue(WindowInventory.permitsPointer(point, in: record, rows: [observation]))
        XCTAssertFalse(WindowInventory.permitsPointer(CGPoint(x: CGFloat.infinity, y: 130), in: record, rows: [observation]))
        XCTAssertFalse(WindowInventory.permitsPointer(CGPoint(x: 800, y: 130), in: record, rows: [observation]))
        XCTAssertFalse(WindowInventory.permitsPointer(point, in: record, rows: [row(38, pid: 15, bounds: secondMonitorBounds)]))
        XCTAssertFalse(WindowInventory.permitsPointer(point, in: record, rows: [row(37, pid: 16, bounds: secondMonitorBounds)]))
        XCTAssertFalse(WindowInventory.permitsPointer(point, in: record, rows: [row(37, pid: 15, bounds: secondMonitorBounds, onScreen: false)]))
        XCTAssertFalse(WindowInventory.permitsPointer(point, in: record, rows: [row(37, pid: 15, bounds: secondMonitorBounds.offsetBy(dx: 1, dy: 0))]))
        XCTAssertFalse(WindowInventory.permitsPointer(point, in: record, rows: [observation, row(38, pid: 15, bounds: secondMonitorBounds)]))
    }

    func testSystemSettingsAndPasswordManagersDoNotEnterTheInventory() {
        XCTAssertFalse(WindowInventory.mayList(bundleID: "com.apple.systempreferences"))
        XCTAssertFalse(WindowInventory.mayList(bundleID: "com.apple.Passwords"))
        XCTAssertFalse(WindowInventory.mayList(bundleID: "com.1password.1password"))
        XCTAssertFalse(WindowInventory.mayList(bundleID: nil))
        XCTAssertTrue(WindowInventory.mayList(bundleID: "com.apple.Notes"))
    }

    /// TASK-3.11 — in a terminal, a script runner or the process list a typed line or a press runs a command or
    /// ends a process, so the computer never opens, lists or works in one: a refused act cannot be reached there.
    /// Ordinary apps stay open to it.
    func testTerminalsScriptRunnersAndTheProcessListDoNotEnterTheInventory() {
        for bundleID in ["com.apple.Terminal", "com.apple.ActivityMonitor", "com.apple.ScriptEditor2", "com.apple.Automator",
                         "com.googlecode.iterm2", "dev.warp.Warp-Stable", "net.kovidgoyal.kitty", "org.alacritty",
                         "com.github.wez.wezterm", "com.mitchellh.ghostty", "co.zeit.hyper", "COM.APPLE.TERMINAL"] {
            XCTAssertFalse(WindowInventory.mayList(bundleID: bundleID), bundleID)
        }
        for bundleID in ["com.apple.calculator", "com.apple.Notes", "com.apple.TextEdit", "com.apple.finder",
                         "com.google.Chrome", "company.thebrowser.Browser"] {
            XCTAssertTrue(WindowInventory.mayList(bundleID: bundleID), bundleID)
        }
    }
}
