import ApplicationServices
import XCTest
@testable import MetaWhisp

final class WindowMenuTests: XCTestCase {
    func testPathRequiresAtLeastAMenuAndAnItem() throws {
        XCTAssertEqual(try XCTUnwrap(WindowMenuPath(" Playback > Next ")).titles, ["Playback", "Next"])
        for input in ["Playback", "Playback >> Next", "> Next", "Playback > Next\nPlay"] {
            XCTAssertNil(WindowMenuPath(input), input)
        }
    }

    /// Whether a menu is open, from what its item and it say. Measured on a signed build, macOS 26.5, 2026-12-03:
    /// Calculator's opened app menu said expanded=0 selected=1 visible=9 children=9 for the whole wait, so every
    /// menu act ended "the opened submenu could not be confirmed". A selected item with its items visible is open,
    /// whatever `expanded` says; an item neither expanded nor selected is not known to be.
    func testAnOpenMenuIsKnownByItsSelectedItemAndVisibleItems() {
        typealias Case = (expanded: Bool?, selected: Bool?, visible: Int?, children: Int?, state: WindowMenu.MenuState)
        let cases: [Case] = [
            (false, true, 9, 9, .opened),          // macOS 26.5, as measured
            (true, nil, nil, nil, .opened), (true, false, 0, 9, .opened),
            (nil, nil, 9, 9, .opened), (nil, true, 9, 9, .opened), (nil, false, 9, 9, .opened),
            (false, false, 9, 9, .unknown), (false, nil, 9, 9, .unknown),   // items visible, the item says closed
            (false, true, 0, 9, .closed), (false, false, 0, 9, .closed), (false, nil, nil, nil, .closed),
            (nil, nil, 0, 9, .closed), (nil, true, 0, 9, .closed),
            (nil, nil, nil, nil, .unknown), (nil, nil, 0, 0, .unknown), (nil, true, nil, 9, .unknown),
        ]
        for c in cases {
            XCTAssertEqual(WindowMenu.state(expanded: c.expanded, selected: c.selected, visible: c.visible, children: c.children),
                           c.state, "expanded=\(String(describing: c.expanded)) selected=\(String(describing: c.selected)) "
                           + "visible=\(String(describing: c.visible)) children=\(String(describing: c.children))")
        }
    }

    func testOnlyOneExactEnabledMatchCanBeChosen() {
        let items: [(title: String?, enabled: Bool)] = [("Next", true), ("Next Album", true), (nil, false), ("Stop", false)]
        XCTAssertEqual(WindowMenuPath.uniqueEnabledIndex("Next", in: items), 0)
        XCTAssertNil(WindowMenuPath.uniqueEnabledIndex("next", in: items))
        XCTAssertNil(WindowMenuPath.uniqueEnabledIndex("Stop", in: items))
        XCTAssertNil(WindowMenuPath.uniqueEnabledIndex("Next", in: items + [("Next", false)]))
        XCTAssertNil(WindowMenuPath.uniqueEnabledIndex("Missing", in: items))
    }

    func testMenuOnlyRequiresPositiveAbsenceAndRejectsAWindowOfTheFocusedElement() {
        XCTAssertTrue(WindowMenuOnlyScope.confirmsNoWindow(
            focused: .attributeUnsupported, main: .attributeUnsupported, listed: .success, listIsEmpty: true
        ))
        XCTAssertTrue(WindowMenuOnlyScope.confirmsNoWindow(
            focused: .noValue, main: .attributeUnsupported, listed: .attributeUnsupported, listIsEmpty: false
        ))
        XCTAssertFalse(WindowMenuOnlyScope.confirmsNoWindow(
            focused: .attributeUnsupported, main: .attributeUnsupported, listed: .attributeUnsupported, listIsEmpty: false
        ))
        XCTAssertFalse(WindowMenuOnlyScope.confirmsNoWindow(
            focused: .cannotComplete, main: .noValue, listed: .success, listIsEmpty: true
        ))
        XCTAssertFalse(WindowMenuOnlyScope.confirmsNoWindow(
            focused: .noValue, main: .noValue, listed: .success, listIsEmpty: false
        ))
        for topLevel in [AXError.success, .cannotComplete] {
            XCTAssertFalse(WindowMenuOnlyScope.confirmsNoWindow(
                focused: .noValue, main: .noValue, listed: .success, listIsEmpty: true, focusedTopLevel: topLevel
            ))
        }
    }

    func testMenuRechecksOwnershipAndDeadlineAfterReadingFocus() {
        var appIsOwned = true
        var withinBudget = true
        XCTAssertTrue(WindowMenu.canAct(
            ownsFocus: { true }, ownsApp: { appIsOwned }, withinBudget: { withinBudget }
        ))
        XCTAssertFalse(WindowMenu.canAct(
            ownsFocus: { appIsOwned = false; return true },
            ownsApp: { appIsOwned }, withinBudget: { withinBudget }
        ))
        appIsOwned = true
        XCTAssertFalse(WindowMenu.canAct(
            ownsFocus: { withinBudget = false; return true },
            ownsApp: { appIsOwned }, withinBudget: { withinBudget }
        ))
    }
}
