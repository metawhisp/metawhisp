import XCTest
@testable import MetaWhisp

/// TASK-37 — the "a call started" card had one source, the screen monitor, which runs only while Screen Context is in
/// force: with Screen Context off (or closed by the plan) no card ever appeared. Call detection follows Meeting
/// Recording and Auto-detect calls, so the once-a-second look at the front window, which auto-start already had, feeds
/// the card whenever the screen monitor is not running.
@MainActor
final class CallWatchTests: XCTestCase {
    private func plan(meetings: Bool = true, detect: Bool = true, autoStart: Bool, monitor: Bool) -> CallWatch.Plan {
        CallWatch.plan(meetingsOn: meetings, autoDetect: detect, autoStart: autoStart, screenMonitorRuns: monitor)
    }

    // MARK: - what the look is for

    func testNothingIsLookedAtWithMeetingsOrAutoDetectOff() {
        for (meetings, detect) in [(false, true), (true, false), (false, false)] {
            for autoStart in [false, true] {
                for monitor in [false, true] {
                    XCTAssertEqual(plan(meetings: meetings, detect: detect, autoStart: autoStart, monitor: monitor), .off,
                                   "meetings \(meetings), auto-detect \(detect)")
                }
            }
        }
    }

    /// The bug: Screen Context off and Auto-start off left no look at all, so no card.
    func testWithoutTheScreenMonitorTheLookFeedsTheCard() {
        XCTAssertEqual(plan(autoStart: false, monitor: false), CallWatch.Plan(looks: true, feedsCard: true, asksGate: false))
        XCTAssertEqual(plan(autoStart: true, monitor: false), CallWatch.Plan(looks: true, feedsCard: true, asksGate: true))
    }

    /// One source at a time: while the screen monitor runs, the card is its alone, as before.
    func testWhileTheScreenMonitorRunsTheCardIsItsAlone() {
        XCTAssertEqual(plan(autoStart: true, monitor: true), CallWatch.Plan(looks: true, feedsCard: false, asksGate: true))
        XCTAssertEqual(plan(autoStart: false, monitor: true), .off)
    }

    // MARK: - the Screen Context list

    /// An app the list excludes is not read for the card and gets none. Auto-start's own look is as it was.
    func testAnExcludedAppIsNotReadForTheCard() {
        let cardOnly = plan(autoStart: false, monitor: false)
        XCTAssertFalse(cardOnly.reads(excludedApp: true))
        XCTAssertFalse(cardOnly.tellsCard(excludedApp: true))
        XCTAssertTrue(cardOnly.reads(excludedApp: false))
        XCTAssertTrue(cardOnly.tellsCard(excludedApp: false))

        let both = plan(autoStart: true, monitor: false)
        XCTAssertTrue(both.reads(excludedApp: true), "auto-start's look does not ask the list, as before")
        XCTAssertFalse(both.tellsCard(excludedApp: true))

        let gateOnly = plan(autoStart: true, monitor: true)
        XCTAssertTrue(gateOnly.reads(excludedApp: false))
        XCTAssertFalse(gateOnly.tellsCard(excludedApp: false))
    }

    // MARK: - one record of what the card was told

    /// Codex review of TASK-37, P2: with a record of its own, the look could announce a call, hand the card to the
    /// screen monitor while an excluded app was in front, and the monitor, whose own record said "no call", never
    /// told the card the call was over: the session stayed open and the next call got no card. Both looks keep one
    /// record, the detector's, so whichever looks next tells the end.
    func testACallToldByOneLookIsEndedByTheOther() throws {
        let app = try OnboardingWindowTests.codeLines(of: "App/AppDelegate.swift")
        XCTAssertFalse(app.contains { $0.contains("CallWatch.Sighting") || $0.contains("callCardSighting") },
                       "the loop keeps no record of its own")
        let loop = try XCTUnwrap(app.firstIndex { $0.contains("func startMeetingAutoStartTickLoop()") })
        let end = try XCTUnwrap(app[loop...].firstIndex { $0.contains("func frontmostWindowTitle(") })
        XCTAssertEqual(app[loop..<end].filter { $0.contains("self.screenContext.noteCallDetection(callName)") }.count, 1)

        let screen = ScreenContextService()
        XCTAssertTrue(screen.noteCallDetection("Google Meet"), "the loop's look tells the call")
        XCTAssertFalse(screen.noteCallDetection("Google Meet"), "the monitor's look, the same call: nothing new")
        XCTAssertTrue(screen.noteCallDetection(nil), "the monitor's look tells its end")
        XCTAssertTrue(screen.noteCallDetection("Google Meet"), "the next call is told again")
    }

    // MARK: - the $5 plan with a transcription key only

    /// Calls are open and the screen is closed: the screen monitor does not run, and the card comes from the look.
    func testOnFiveDollarsWithASpeechKeyTheCardComesWithoutTheScreen() {
        XCTAssertTrue(ScreenAndCalls.callsOpen(plan: .transcription, textKey: false, speechKey: true))
        XCTAssertFalse(ScreenAndCalls.screenOpen(plan: .transcription, textKey: false))
        XCTAssertTrue(plan(autoStart: false, monitor: false).feedsCard)
    }

    // MARK: - the look itself

    /// The 1-second loop asks the rule with the screen monitor's own state, asks the list before it reads a window,
    /// and hands a change to the card's handler.
    func testTheLoopLooksByTheRule() throws {
        let app = try OnboardingWindowTests.codeLines(of: "App/AppDelegate.swift")
        let loop = try XCTUnwrap(app.firstIndex { $0.contains("func startMeetingAutoStartTickLoop()") })
        let end = try XCTUnwrap(app[loop...].firstIndex { $0.contains("func frontmostWindowTitle(") })
        let body = Array(app[loop..<end])
        let rule = try XCTUnwrap(body.firstIndex { $0.contains("CallWatch.plan(") })
        XCTAssertTrue(body[rule...(rule + 4)].contains { $0.contains("screenMonitorRuns: self.screenContext.isActive") })
        let list = try XCTUnwrap(body.firstIndex { $0.contains("ScreenContextPolicy.isCaptureAllowed(") })
        let asked = try XCTUnwrap(body.firstIndex { $0.contains("watch.reads(excludedApp:") })
        let read = try XCTUnwrap(body.firstIndex { $0.contains("self.frontmostWindowTitle(pid:") })
        XCTAssertLessThan(list, asked)
        XCTAssertLessThan(asked, read, "the list is asked before a window is read")
        let told = try XCTUnwrap(body.firstIndex { $0.contains("watch.tellsCard(excludedApp:") })
        XCTAssertTrue(body[told...(told + 2)].contains { $0.contains("page != .unknown") },
                      "a page that could not be read is not the end of a call (TASK-28)")
        XCTAssertTrue(body[told...(told + 6)].contains { $0.contains("self.handleCallContext(") })
        let autoStart = body.filter { $0.contains("callsAutoStartEnabled") }
        XCTAssertEqual(autoStart.count, 1, "Auto-start is read once, for the rule")
        XCTAssertTrue(autoStart.allSatisfy { $0.contains("autoStart: AppSettings.shared.callsAutoStartEnabled") },
                      "Auto-start being off no longer ends the look")
    }
}
