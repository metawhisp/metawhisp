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
