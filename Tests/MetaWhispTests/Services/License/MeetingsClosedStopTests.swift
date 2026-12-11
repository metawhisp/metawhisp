import XCTest
@testable import MetaWhisp

/// TASK-26 (owner, 2026-12-03) — a meeting being recorded stops when meetings stop being in force while the user's own
/// switch stays on: the plan moved to $5, or on $5 the key that opened calls no longer works for them (the provider
/// switched, the key removed). Codex review of 605c831, P1 2: the recording went on, microphone and system audio, with
/// no plan or key that has meetings.
final class MeetingsClosedStopTests: XCTestCase {
    func testOnlyMeetingsClosingUnderARecordingStopIt() {
        XCTAssertTrue(MeetingsClosedStop.stops(.stop, choice: true, recording: true), "the plan or the key closed them")
        XCTAssertFalse(MeetingsClosedStop.stops(.stop, choice: true, recording: false), "nothing is being recorded")
        XCTAssertFalse(MeetingsClosedStop.stops(.stop, choice: false, recording: true),
                       "the user's own switch: it never stopped a recording, and does not now")
        XCTAssertFalse(MeetingsClosedStop.stops(nil, choice: true, recording: true), "nothing changed")
        XCTAssertFalse(MeetingsClosedStop.stops(.start(ask: false), choice: true, recording: true), "they came back")
    }

    /// The app's own end, not a person's: the call is not held for good, and what was recorded is saved and
    /// transcribed as at any end.
    func testItIsTheAppsOwnEnd() {
        XCTAssertEqual(StopOutcome.of(stopReason: MeetingsClosedStop.reason), .ended)
        XCTAssertFalse(CalendarAutoStartRetry.isRefusal(stopReason: MeetingsClosedStop.reason))
    }

    /// Where the change of what is in force is seen, the recording is stopped, on the main actor, asked again there;
    /// and the stop says why, in the words a meeting's start says it.
    func testTheObserverStopsTheRecordingAndSaysWhy() throws {
        let app = try OnboardingWindowTests.codeLines(of: "App/AppDelegate.swift")
        let observer = try XCTUnwrap(app.firstIndex { $0.contains("private func observeIntelligenceSettings()") })
        let step = try XCTUnwrap(app[observer...].firstIndex { $0.contains("let meetingStep = meetingSwitch.step(") })
        let decided = try XCTUnwrap(app[step...].firstIndex { $0.contains("MeetingsClosedStop.stops(meetingStep") })
        XCTAssertTrue(app[decided...(decided + 8)].contains { $0.contains("self.stopForClosedMeetings()") })
        let stop = try XCTUnwrap(app.firstIndex { $0.contains("private func stopForClosedMeetings()") })
        let body = app[stop...(stop + 6)]
        XCTAssertTrue(body.contains { $0.contains("!AppSettings.shared.meetingsOn") && $0.contains("meetingRecorder.isRecording") },
                      "asked again on the main actor")
        XCTAssertTrue(body.contains { $0.contains("stopMeetingRecording(reason: MeetingsClosedStop.reason)") })
        let stopper = try XCTUnwrap(app.firstIndex { $0.contains("private func stopMeetingRecording(reason: String)") })
        let note = try XCTUnwrap(app[stopper...].firstIndex { $0.contains("reason == MeetingsClosedStop.reason") })
        XCTAssertTrue(app[note...(note + 2)].contains { $0.contains("keepFinalizationNote(ScreenAndCalls.meetingsClosed") })
    }
}
