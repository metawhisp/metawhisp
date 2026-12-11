import XCTest
@testable import MetaWhisp

/// TASK-46 — a call's room, as one key the window in front and a calendar event's link both give, so the app can tell
/// one call from the next and name a call by its meeting.
@MainActor
final class CallIdentityTests: XCTestCase {

    private func url(_ s: String) -> URL { URL(string: s)! }

    // MARK: - The window in front

    func testAMeetRoomAddressIsItsCode() {
        XCTAssertEqual(CallIdentity.room(bundleID: "com.google.Chrome",
                                         pageURL: url("https://meet.google.com/abc-defg-hij?authuser=0"),
                                         windowTitle: "Meet - abc-defg-hij - Google Chrome"),
                       "meet:abc-defg-hij")
        XCTAssertEqual(CallIdentity.room(bundleID: "company.thebrowser.dia",
                                         pageURL: url("https://meet.google.com/ABC-DEFG-HIJ"),
                                         windowTitle: "Work: Meet - abc-d…"),
                       "meet:abc-defg-hij")
    }

    func testTwoMeetRoomsAreTwoCalls() {
        let a = CallIdentity.room(bundleID: "com.google.Chrome", pageURL: url("https://meet.google.com/abc-defg-hij"),
                                  windowTitle: "")
        let b = CallIdentity.room(bundleID: "com.google.Chrome", pageURL: url("https://meet.google.com/xyz-wxyz-uvw"),
                                  windowTitle: "")
        XCTAssertNotNil(a)
        XCTAssertNotEqual(a, b)
    }

    func testAMeetPageThatIsNoRoomHasNoRoom() {
        for page in ["https://meet.google.com/", "https://meet.google.com/landing", "https://meet.google.com/new",
                     "https://meet.google.com/abc-defg-hij/extra"] {
            XCTAssertNil(CallIdentity.room(bundleID: "com.google.Chrome", pageURL: url(page), windowTitle: "Meet"),
                         page)
        }
    }

    func testWithoutAnAddressTheTitleCodeNamesTheRoom() {
        // Arc shows the code alone; some Chrome windows show "code - Google Chrome - profile".
        XCTAssertEqual(CallIdentity.room(bundleID: "company.thebrowser.Browser", pageURL: nil,
                                         windowTitle: "gpq-mmkq-iaz"), "meet:gpq-mmkq-iaz")
        XCTAssertEqual(CallIdentity.room(bundleID: "com.google.Chrome", pageURL: nil,
                                         windowTitle: "abc-defg-hij - Google Chrome - Work"), "meet:abc-defg-hij")
    }

    func testAKnownAddressOfAnotherSiteIsNoRoomWhateverTheTitle() {
        XCTAssertNil(CallIdentity.room(bundleID: "com.google.Chrome",
                                       pageURL: url("https://calendar.google.com/calendar/r"),
                                       windowTitle: "abc-defg-hij - Google Calendar"))
    }

    func testAZoomWebMeetingIsItsNumber() {
        XCTAssertEqual(CallIdentity.room(bundleID: "com.google.Chrome",
                                         pageURL: url("https://app.zoom.us/wc/81234567890/join?fromPWA=1"),
                                         windowTitle: "Zoom"), "zoom:81234567890")
        XCTAssertEqual(CallIdentity.room(bundleID: "com.apple.Safari",
                                         pageURL: url("https://zoom.us/wc/join/81234567890"),
                                         windowTitle: "Zoom"), "zoom:81234567890")
        XCTAssertEqual(CallIdentity.room(bundleID: "com.google.Chrome",
                                         pageURL: url("https://us06web.zoom.us/j/81234567890?pwd=abc"),
                                         windowTitle: "Zoom"), "zoom:81234567890")
    }

    func testCallsWithoutARoomHaveNone() {
        XCTAssertNil(CallIdentity.room(bundleID: "com.google.Chrome",
                                       pageURL: url("https://teams.microsoft.com/v2/"),
                                       windowTitle: "Meeting | Microsoft Teams"))
        // A native call app is told apart by its microphone, not by its window.
        XCTAssertNil(CallIdentity.room(bundleID: "us.zoom.xos", pageURL: nil, windowTitle: "Zoom Meeting"))
        XCTAssertNil(CallIdentity.room(bundleID: "com.tinyspeck.slackmacgap", pageURL: nil,
                                       windowTitle: "Huddle with abc-defg-hij"))
    }

    // MARK: - A calendar event's link

    func testAnEventsMeetLinkIsTheSameKeyAsTheRoom() {
        let event = CallIdentity.rooms(inLinks: [nil, nil, "Join with Google Meet\n<https://meet.google.com/abc-defg-hij>\nOr dial"])
        let window = CallIdentity.room(bundleID: "com.google.Chrome", pageURL: url("https://meet.google.com/abc-defg-hij"),
                                       windowTitle: "")
        XCTAssertEqual(event, ["meet:abc-defg-hij"])
        XCTAssertTrue(window.map(event.contains) ?? false)
    }

    func testAnEventsZoomLinkIsTheSameKeyAsTheWebMeeting() {
        XCTAssertEqual(CallIdentity.rooms(inLinks: ["https://us06web.zoom.us/j/81234567890?pwd=x", nil, nil]),
                       ["zoom:81234567890"])
    }

    func testEveryCallLinkOfAnEventCounts() {
        // An event edited to a new room may still carry the old link in its notes: both are kept, so the room the
        // user is in matches either way (review S2, P2 14).
        XCTAssertEqual(CallIdentity.rooms(inLinks: [nil, "https://meet.google.com/abc-defg-hij",
                                                    "old: https://meet.google.com/xyz-wxyz-uvw new: https://zoom.us/j/81234567890"]),
                       ["meet:abc-defg-hij", "meet:xyz-wxyz-uvw", "zoom:81234567890"])
    }

    func testALinkInsideMarkupIsFound() {
        // Notes written as Markdown or HTML (Exchange invites) wrap the link in other characters (review S2-R2).
        XCTAssertEqual(CallIdentity.rooms(inLinks: ["[Join](https://meet.google.com/abc-defg-hij)"]),
                       ["meet:abc-defg-hij"])
        XCTAssertEqual(CallIdentity.rooms(inLinks: [#"<a href="https://us06web.zoom.us/j/81234567890?pwd=x">Join</a>"#]),
                       ["zoom:81234567890"])
        XCTAssertEqual(CallIdentity.rooms(inLinks: ["Join:https://meet.google.com/abc-defg-hij."]),
                       ["meet:abc-defg-hij"])
    }

    func testAnEventWithoutACallLinkHasNoRoom() {
        XCTAssertEqual(CallIdentity.rooms(inLinks: [nil, "Room 4, 2nd floor", "Agenda: budget"]), [])
        XCTAssertEqual(CallIdentity.rooms(inLinks: ["https://teams.microsoft.com/l/meetup-join/19%3ameeting_x%40thread.v2/0"]), [])
        XCTAssertEqual(CallIdentity.rooms(inLinks: ["https://meet.google.com/landing"]), [])
        XCTAssertEqual(CallIdentity.rooms(inLinks: []), [])
    }
}
