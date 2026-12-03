import XCTest
@testable import MetaWhisp

/// TDD coverage for `SystemAudioCaptureService.detectCallContext` (2026-04-29).
/// Behavior locked in here AFTER user reported Phase A's strict title-matching
/// for Zoom kept missing real calls (titles like "Personal Meeting Room",
/// "Waiting for host" don't contain "Zoom Meeting"). Result: Zoom + Teams
/// moved back to always-call (bundle match alone fires detection).
@MainActor
final class CallContextDetectionTests: XCTestCase {

    // MARK: - Always-call bundles (bundle match alone is enough)

    func test_zoom_anyTitle_detectedAsCall() {
        // ANY Zoom window — "Zoom Meeting", "Personal Meeting Room",
        // "Waiting for host", even just "Zoom" — should be treated as a call.
        // Trade-off: clicking idle Zoom Workplace home triggers a 5s countdown.
        // Acceptable because missing real calls is far worse than dismissing
        // an unwanted countdown.
        XCTAssertEqual(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "us.zoom.xos", appName: "Zoom",
                windowTitle: "User's Personal Meeting Room", pageURL: nil
            ), "Zoom"
        )
        XCTAssertEqual(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "us.zoom.xos", appName: "Zoom",
                windowTitle: "Zoom Meeting", pageURL: nil
            ), "Zoom"
        )
        XCTAssertEqual(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "us.zoom.xos", appName: "Zoom",
                windowTitle: "", pageURL: nil
            ), "Zoom"
        )
    }

    func test_teams_anyTitle_detectedAsCall() {
        XCTAssertEqual(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "com.microsoft.teams2", appName: "Teams",
                windowTitle: "Daily Standup", pageURL: nil
            ), "Teams"
        )
        XCTAssertEqual(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "com.microsoft.teams", appName: "Teams",
                windowTitle: "", pageURL: nil
            ), "Teams"
        )
    }

    func test_faceTime_detectedAsCall() {
        XCTAssertEqual(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "com.apple.FaceTime", appName: "FaceTime",
                windowTitle: "FaceTime", pageURL: nil
            ), "FaceTime"
        )
    }

    // MARK: - Dual-mode bundles (title indicator REQUIRED)

    func test_slack_withoutHuddle_returnsNil() {
        // Just clicking Slack to read a thread shouldn't trigger detection.
        XCTAssertNil(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "com.tinyspeck.slackmacgap", appName: "Slack",
                windowTitle: "MetaWhisp — #general", pageURL: nil
            )
        )
    }

    func test_slack_withHuddle_detectsSlack() {
        XCTAssertEqual(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "com.tinyspeck.slackmacgap", appName: "Slack",
                windowTitle: "Huddle in #general", pageURL: nil
            ), "Slack"
        )
    }

    func test_discord_withVoiceConnected_detectsDiscord() {
        XCTAssertEqual(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "com.discord.Discord", appName: "Discord",
                windowTitle: "Voice Connected — #lounge", pageURL: nil
            ), "Discord"
        )
    }

    // MARK: - Browser path (Meet / Teams web / Zoom web)

    func test_chrome_withMeetURL_detectsGoogleMeet() {
        XCTAssertEqual(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "com.google.Chrome", appName: "Google Chrome",
                windowTitle: "meet.google.com/abc-defg-hij", pageURL: nil
            ), "Google Meet"
        )
    }

    func test_chrome_withMeetEmDash_detectsGoogleMeet() {
        XCTAssertEqual(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "com.google.Chrome", appName: "Google Chrome",
                windowTitle: "Meet – DAILY STANDUP — Some Notes", pageURL: nil
            ), "Google Meet"
        )
    }

    func test_arc_withRoomCodeOnly_detectsGoogleMeet() {
        XCTAssertEqual(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "company.thebrowser.Browser", appName: "Arc",
                windowTitle: "abc-defg-hij", pageURL: nil
            ), "Google Meet"
        )
    }

    func test_chrome_unrelatedTab_returnsNil() {
        XCTAssertNil(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "com.google.Chrome", appName: "Google Chrome",
                windowTitle: "GitHub - some/repo", pageURL: nil
            )
        )
    }

    // MARK: - The tab's address (TASK-28)

    /// Dia titles its window "<Space>: <tab title>" and cuts the tab title, with a plain hyphen after "Meet": the
    /// owner's call on 2026-12-01 showed "<Space>: Meet - abc-d…" and was never seen. The tab's address names the
    /// room whatever the title says.
    func test_dia_cutSpaceTitle_withMeetRoomAddress_detectsGoogleMeet() {
        XCTAssertEqual(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "company.thebrowser.dia", appName: "Dia",
                windowTitle: "WORK: Meet - abc-d\u{2026}",
                pageURL: URL(string: "https://meet.google.com/abc-defg-hij?authuser=0")
            ), "Google Meet"
        )
    }

    /// The same title with no address read stays unrecognised: the address, not a looser title rule, is the fix.
    func test_dia_cutSpaceTitle_withoutAddress_returnsNil() {
        XCTAssertNil(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "company.thebrowser.dia", appName: "Dia",
                windowTitle: "WORK: Meet - abc-d\u{2026}", pageURL: nil
            )
        )
    }

    /// A Meet room's address is a call in any browser, whatever its window title.
    func test_meetRoomAddress_anyBrowser_detectsGoogleMeet() {
        for (bundle, app) in [("com.google.Chrome", "Google Chrome"), ("com.apple.Safari", "Safari"),
                              ("company.thebrowser.Browser", "Arc")] {
            XCTAssertEqual(
                SystemAudioCaptureService.detectCallContext(
                    bundleID: bundle, appName: app, windowTitle: "Untitled",
                    pageURL: URL(string: "https://meet.google.com/abc-defg-hij")
                ), "Google Meet", app
            )
        }
    }

    /// Meet's own pages that are not a room — the start page, a new-meeting link, the landing — start nothing,
    /// even though their titles say "Google Meet": a known address on Meet's host decides.
    func test_meetPagesThatAreNotARoom_returnNil() {
        for address in ["https://meet.google.com/", "https://meet.google.com/landing", "https://meet.google.com/new",
                        "https://meet.google.com/abc-defg-hij/extra"] {
            XCTAssertNil(
                SystemAudioCaptureService.detectCallContext(
                    bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: "Google Meet",
                    pageURL: URL(string: address)
                ), address
            )
        }
    }

    /// An address on another site leaves the title rules as they are: a Teams web call still answers by its title.
    func test_otherSiteAddress_keepsTheTitleRules() {
        XCTAssertEqual(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: "Weekly | Microsoft Teams",
                pageURL: URL(string: "https://teams.microsoft.com/v2/")
            ), "Teams"
        )
        XCTAssertNil(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "com.google.Chrome", appName: "Google Chrome", windowTitle: "GitHub - some/repo",
                pageURL: URL(string: "https://github.com/some/repo")
            )
        )
    }

    // MARK: - Negative

    func test_unknownBundle_returnsNil() {
        XCTAssertNil(
            SystemAudioCaptureService.detectCallContext(
                bundleID: "com.example.unknown", appName: "Unknown",
                windowTitle: "Whatever", pageURL: nil
            )
        )
    }
}
