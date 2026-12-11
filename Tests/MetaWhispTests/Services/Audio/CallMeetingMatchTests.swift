import XCTest
@testable import MetaWhisp

/// TASK-46 — which calendar meeting a call is (owner D4, 2026-12-08: read it from the screen and match the calendar,
/// not by the clock alone; early join named from the start). The TASK-46 note of the same decision: native apps, what
/// the call window shows, else time; AC #5: no link match falls back to time as today.
@MainActor
final class CallMeetingMatchTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_796_648_400)  // 14:00

    private func event(_ id: String, _ title: String, from start: TimeInterval, to end: TimeInterval,
                       rooms: Set<String> = []) -> CalendarOccurrence {
        CalendarOccurrence(eventID: id, title: title, start: now.addingTimeInterval(start),
                           end: now.addingTimeInterval(end), callRooms: rooms)!
    }

    private lazy var a = event("A", "Planning", from: -3600, to: 300, rooms: ["meet:aaa-aaaa-aaa"])
    private lazy var b = event("B", "Feedback", from: 0, to: 900, rooms: ["meet:bbb-bbbb-bbb"])
    private lazy var c = event("C", "Design review", from: 600, to: 2400, rooms: ["zoom:81234567890"])

    private func pick(room: String?, title: String? = nil, _ events: [CalendarOccurrence],
                      excluding: String? = nil) -> String? {
        CallMeetingMatch.pick(room: room, windowTitle: title, candidates: events, now: now, excluding: excluding)?.eventID
    }

    // MARK: - The room on screen decides

    func testTheRoomOnScreenNamesTheMeetingWhateverTheClock() {
        // A still runs to 14:05, B started at 14:00: the user in A's room is in A.
        XCTAssertEqual(pick(room: "meet:aaa-aaaa-aaa", [a, b]), "A")
        XCTAssertEqual(pick(room: "meet:bbb-bbbb-bbb", [a, b]), "B")
    }

    func testAnEarlyJoinIsNamedFromTheStart() {
        // C starts at 14:10; the user joined its room at 14:00.
        XCTAssertEqual(pick(room: "zoom:81234567890", [a, b, c]), "C")
    }

    func testAMeetingFarAheadIsNotAnEarlyJoin() {
        let later = event("L", "Later", from: 1800, to: 3600, rooms: ["meet:lll-llll-lll"])
        XCTAssertNil(pick(room: "meet:lll-llll-lll", [later]))
    }

    func testAMeetingThatEndedIsNotPicked() {
        let ended = event("E", "Ended", from: -3600, to: -60, rooms: ["meet:eee-eeee-eee"])
        XCTAssertNil(pick(room: "meet:eee-eeee-eee", [ended]))
    }

    func testTheSameRoomForTwoMeetingsPicksTheOneRunning() {
        // A personal meeting room used by back-to-back meetings.
        let first = event("P1", "One", from: -1800, to: 300, rooms: ["zoom:111"])
        let second = event("P2", "Two", from: 300, to: 1800, rooms: ["zoom:111"])
        XCTAssertEqual(pick(room: "zoom:111", [second, first]), "P1")
    }

    func testARoomTheCalendarContradictsIsNoMeeting() {
        // In a room no event links to, while the running events link elsewhere: not by the clock.
        XCTAssertNil(pick(room: "meet:zzz-zzzz-zzz", [a, b]))
    }

    // MARK: - A call app's window

    func testACallAppsWindowTitleNamesTheMeeting() {
        let teams = event("T", "Feedback", from: 0, to: 900)
        let other = event("O", "Planning", from: -600, to: 600)
        XCTAssertEqual(pick(room: nil, title: "Feedback | Microsoft Teams", [other, teams]), "T")
    }

    func testAShortTitleDoesNotMatchByAccident() {
        let short = event("S", "Hi", from: -60, to: 900)
        let running = event("R", "Weekly", from: -30, to: 900)
        XCTAssertEqual(pick(room: nil, title: "Highlights - Zoom", [short, running]), "R",
                       "a two-letter title is no match; the time decides")
    }

    // MARK: - Else the clock, when nothing contradicts it

    func testWithoutARoomTheRunningMeetingNamesIt() {
        XCTAssertEqual(pick(room: nil, title: "Zoom Meeting", [a, b]), "B", "the latest start running now")
    }

    func testARoomWithAMeetingThatHasNoLinkFallsBackToTheClock() {
        let noLink = event("N", "Interview", from: -300, to: 1800)
        XCTAssertEqual(pick(room: "meet:zzz-zzzz-zzz", [noLink]), "N")
    }

    func testThePreviousRecordingsMeetingIsNotPickedAgainByTheClock() {
        let only = event("N", "Interview", from: -300, to: 1800)
        XCTAssertNil(pick(room: nil, [only], excluding: only.key))
        XCTAssertEqual(pick(room: nil, [only, event("M", "Next", from: -10, to: 900)], excluding: only.key), "M")
    }

    func testNoMeetingAtAllIsNone() {
        XCTAssertNil(pick(room: "meet:aaa-aaaa-aaa", []))
        XCTAssertNil(pick(room: nil, []))
    }

    // MARK: - An event's rooms come from its links

    func testAnOccurrenceKeepsNoRoomsUnlessGiven() {
        let plain = CalendarOccurrence(eventID: "X", title: "X", start: now, end: now.addingTimeInterval(60))!
        XCTAssertEqual(plain.callRooms, [])
    }
}
