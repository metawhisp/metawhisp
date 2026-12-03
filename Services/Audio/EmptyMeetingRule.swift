import Foundation

/// TASK-28, owner 2026-12-01: "an empty recording, where nothing was heard, is not saved; try again while the
/// meeting runs". A recording the app started by itself whose loudest moment stayed below the silence guard's
/// threshold heard nothing: it is not saved, so no empty meeting and recap appear, and its calendar event may be
/// tried again (`CalendarAutoStartRetry`). A recording the person started by hand is theirs, empty or not.
enum EmptyMeetingRule {
    static func shouldDiscard(autoStarted: Bool, peakRMS: Float) -> Bool {
        autoStarted && peakRMS < MeetingRecorder.silenceRMSThreshold
    }
}
