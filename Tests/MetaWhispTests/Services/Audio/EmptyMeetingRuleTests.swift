import XCTest
@testable import MetaWhisp

/// TASK-28, owner 2026-12-01: "an empty recording, where nothing was heard, is not saved". The 16:00 calendar
/// start ran into a call nobody had joined yet: three minutes whose loudest moment (rawRMS 0.0041) never reached the
/// silence threshold were saved as a meeting with a recap of ten characters.
final class EmptyMeetingRuleTests: XCTestCase {

    func testAnAutomaticRecordingThatHeardNothingIsNotSaved() {
        XCTAssertTrue(EmptyMeetingRule.shouldDiscard(autoStarted: true, peakRMS: 0.0041))
        XCTAssertTrue(EmptyMeetingRule.shouldDiscard(autoStarted: true, peakRMS: 0))
    }

    /// The pair: a sound at the silence threshold or above is a meeting, and a recording the person started by hand
    /// is theirs to keep, empty or not.
    func testWhatWasHeardOrStartedByHandIsSaved() {
        XCTAssertFalse(EmptyMeetingRule.shouldDiscard(autoStarted: true, peakRMS: MeetingRecorder.silenceRMSThreshold))
        XCTAssertFalse(EmptyMeetingRule.shouldDiscard(autoStarted: true, peakRMS: 0.05))
        XCTAssertFalse(EmptyMeetingRule.shouldDiscard(autoStarted: false, peakRMS: 0))
    }
}
