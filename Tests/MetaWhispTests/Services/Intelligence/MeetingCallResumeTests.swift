import XCTest
import SwiftData
@testable import MetaWhisp

/// TASK-46 46.6 — a recording continues a settling meeting only when it is the same call (owner D1, 2026-12-08:
/// another call is a new recording). Without an event, the call app's name was all the grouper had: two Meet rooms
/// within ten minutes, both "Google Meet", became one meeting. The call each recording held is known at its stop
/// (`RecordingCallWatch.meetingCall`); unknown on either side keeps the name rule as before.
@MainActor
final class MeetingCallResumeTests: XCTestCase {

    private let start = Date(timeIntervalSince1970: 1_790_330_400)   // 2026-09-25 10:00 UTC
    private var container: ModelContainer!
    private var grouper: ConversationGrouper!
    private var processed: [ConversationGrouper.Processing] = []

    override func setUp() async throws {
        container = try ModelContainer(for: Schema([HistoryItem.self, Conversation.self]),
                                       configurations: [ModelConfiguration("Test", isStoredInMemoryOnly: true)])
        grouper = ConversationGrouper()
        grouper.configure(modelContainer: container)
        processed = []
        grouper.process = { [unowned self] in self.processed.append($0) }
    }

    private func part(savedAt: Date) throws -> HistoryItem {
        let ctx = ModelContext(container)
        let item = HistoryItem(text: "Them: hello.", language: "en", audioDuration: 60, processingTime: 1)
        item.createdAt = savedAt
        ctx.insert(item)
        try ctx.save()
        item.source = "meeting"
        return item
    }

    /// A "Google Meet" recording from `from` to `to` (seconds after `start`) on `call`.
    private func meet(_ from: TimeInterval, _ to: TimeInterval, call: String?,
                      _ outcome: StopOutcome = .ended) -> RecordingContext {
        RecordingContext.fallback(callName: "Google Meet", startedAt: start.addingTimeInterval(from))
            .stopped(at: start.addingTimeInterval(to), outcome: outcome, call: call)
    }

    private func save(_ recording: RecordingContext) throws -> UUID {
        let saved = try XCTUnwrap(recording.stoppedAt).addingTimeInterval(30)
        return try XCTUnwrap(grouper.assign(historyItem: try part(savedAt: saved), recording: recording)).id
    }

    func testTwoRoomsBehindOneAppNameAreTwoMeetings() throws {
        let a = try save(meet(0, 300, call: "meet:aaa-aaaa-aaa"))
        let b = try save(meet(360, 600, call: "meet:bbb-bbbb-bbb"))
        XCTAssertNotEqual(a, b, "another call is another meeting")
    }

    /// The pair: back in the same room after a break is the same meeting, as before.
    func testTheSameRoomAfterABreakIsOneMeeting() throws {
        let a = try save(meet(0, 300, call: "meet:aaa-aaaa-aaa"))
        let b = try save(meet(360, 600, call: "meet:aaa-aaaa-aaa"))
        XCTAssertEqual(a, b)
    }

    func testACallNotKnownOnEitherSideKeepsTheNameRule() throws {
        let a = try save(meet(0, 300, call: nil))
        XCTAssertEqual(try save(meet(360, 600, call: "meet:bbb-bbbb-bbb")), a, "the meeting's call is not known")
        let c = try save(meet(2000, 2300, call: "meet:ccc-cccc-ccc"))
        XCTAssertEqual(try save(meet(2360, 2600, call: nil)), c, "the part's call is not known")
        XCTAssertNotEqual(try save(meet(2660, 2900, call: "meet:ddd-dddd-ddd")), c, "a part that saw no call clears nothing")
    }

    /// Review I46-5c6 #1 — the first known call a meeting gets is kept: a meeting whose first part saw no call, joined
    /// by a part on X, is X's; a part on Y is another meeting.
    func testAKnownCallJoiningAnUnknownMeetingBecomesItsCall() throws {
        let a = try save(meet(0, 300, call: nil))
        XCTAssertEqual(try save(meet(360, 600, call: "meet:xxx-xxxx-xxx")), a)
        XCTAssertNotEqual(try save(meet(660, 900, call: "meet:yyy-yyyy-yyy")), a)
    }

    /// Review I46-5c6 #2 — both calls known, the call decides, not the name it went by: a Zoom room in a browser is
    /// "Zoom" when its title showed the call and "Call" when the recording moved to it.
    func testTheSameKnownCallUnderAnotherNameIsOneMeeting() throws {
        let room = "zoom:81234567890"
        let a = try save(RecordingContext.fallback(callName: "Zoom", startedAt: start)
            .stopped(at: start.addingTimeInterval(300), outcome: .ended, call: room))
        let b = try save(RecordingContext.fallback(callName: "Call", startedAt: start.addingTimeInterval(360))
            .stopped(at: start.addingTimeInterval(600), outcome: .ended, call: room))
        XCTAssertEqual(a, b)
        // The pair: with a call unknown the name still decides.
        let c = try save(RecordingContext.fallback(callName: "Call", startedAt: start.addingTimeInterval(660))
            .stopped(at: start.addingTimeInterval(900), outcome: .ended, call: nil))
        XCTAssertNotEqual(c, a)
    }

    /// A recording started by hand has no call and no name: it never continues a meeting.
    func testAManualRecordingNeverContinuesAMeeting() throws {
        _ = try save(meet(0, 300, call: "meet:aaa-aaaa-aaa"))
        let manual = try save(RecordingContext.manual(startedAt: start.addingTimeInterval(360))
            .stopped(at: start.addingTimeInterval(600), outcome: .ended))
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<Conversation>()).filter { $0.id == manual }.count, 1)
        XCTAssertEqual(try ModelContext(container).fetch(FetchDescriptor<Conversation>()).count, 2)
    }

    /// The occurrence is the meeting: a calendar event whose call moved to another room is still one meeting.
    func testAnEventDecidesOverTheRoom() throws {
        let event = CalendarOccurrence(eventID: "e", title: "Planning", start: start, end: start.addingTimeInterval(3600))!
        let a = try save(RecordingContext.calendar(event, startedAt: start)
            .stopped(at: start.addingTimeInterval(300), outcome: .ended, call: "meet:aaa-aaaa-aaa"))
        let b = try save(RecordingContext.calendar(event, startedAt: start.addingTimeInterval(360))
            .stopped(at: start.addingTimeInterval(600), outcome: .ended, call: "meet:bbb-bbbb-bbb"))
        XCTAssertEqual(a, b)
    }

    /// A recording of another call still being saved does not hold the meeting from being processed.
    func testAnotherCallStillBeingSavedDoesNotHoldIt() throws {
        let a = try save(meet(0, 300, call: "meet:aaa-aaaa-aaa"))
        grouper.settleMeetings(now: start.addingTimeInterval(1000), inFlight: [meet(400, 900, call: "meet:bbb-bbbb-bbb")])
        XCTAssertEqual(processed.map(\.id), [a])
    }

    /// The pair: the same call still being saved does hold it.
    func testTheSameCallStillBeingSavedHoldsIt() throws {
        _ = try save(meet(0, 300, call: "meet:aaa-aaaa-aaa"))
        grouper.settleMeetings(now: start.addingTimeInterval(1000), inFlight: [meet(400, 900, call: "meet:aaa-aaaa-aaa")])
        XCTAssertTrue(processed.isEmpty)
    }

    /// A part saved while an earlier recording of another call is still being transcribed is processed at once.
    func testAPartDoesNotWaitForAnotherCallsPart() throws {
        let earlier = meet(0, 300, call: "meet:aaa-aaaa-aaa")
        let saved = start.addingTimeInterval(630)
        let b = try XCTUnwrap(grouper.assign(historyItem: try part(savedAt: saved),
                                             recording: meet(360, 600, call: "meet:bbb-bbbb-bbb", .refusal),
                                             inFlight: [earlier])).id
        XCTAssertEqual(processed.map(\.id), [b])
    }

    /// The pair: an earlier part of the same call is waited for.
    func testAPartWaitsForAnEarlierPartOfItsCall() throws {
        let earlier = meet(0, 300, call: "meet:aaa-aaaa-aaa")
        let saved = start.addingTimeInterval(630)
        _ = try grouper.assign(historyItem: try part(savedAt: saved),
                               recording: meet(360, 600, call: "meet:aaa-aaaa-aaa", .refusal), inFlight: [earlier])
        XCTAssertTrue(processed.isEmpty)
    }

    func testTheStopKeepsTheFirstCall() {
        let once = RecordingContext.fallback(callName: "Zoom", startedAt: start)
            .stopped(at: start.addingTimeInterval(60), call: "app:us.zoom.xos")
        XCTAssertEqual(once.stopped(at: start.addingTimeInterval(90), call: "meet:bbb-bbbb-bbb").call, "app:us.zoom.xos")
        XCTAssertNil(RecordingContext.manual(startedAt: start).call, "known at the stop only")
    }
}
