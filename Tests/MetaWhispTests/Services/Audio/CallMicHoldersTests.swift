import XCTest
@testable import MetaWhisp

/// TASK-46 — which call apps hold the microphone, and when a call app's call ended (owner D2: a call app's call is over
/// when it let the microphone go; a call joined after that is a new call).
@MainActor
final class CallMicHoldersTests: XCTestCase {

    // MARK: - Whose microphone

    func testHelpersCountAsTheirApp() {
        XCTAssertEqual(CallMicHolders.appKey("com.google.Chrome.helper"), "com.google.chrome")
        XCTAssertEqual(CallMicHolders.appKey("company.thebrowser.dia.helper"), "company.thebrowser.dia")
        XCTAssertEqual(CallMicHolders.appKey("us.zoom.xos"), "us.zoom.xos")
        XCTAssertEqual(CallMicHolders.appKey("com.microsoft.teams2.helper"), "com.microsoft.teams2")
    }

    func testSafarisAudioProcessIsSafari() {
        XCTAssertEqual(CallMicHolders.appKey("com.apple.WebKit.GPU"), "com.apple.safari")
    }

    func testAppsThatAreNoCallSurfaceAreLeftOut() {
        XCTAssertNil(CallMicHolders.appKey("com.metawhisp.app"))
        XCTAssertNil(CallMicHolders.appKey("com.apple.VoiceMemos"))
        XCTAssertEqual(CallMicHolders.holders(["com.metawhisp.app", "com.google.Chrome.helper", "us.zoom.xos"]),
                       ["com.google.chrome", "us.zoom.xos"])
    }

    func testAnUnreadableCallProcessMakesTheWholeReadUnknown() {
        // A failed read is not a quiet app: it would read as every call ending at once (review S2-R2).
        XCTAssertNil(CallMicHolders.fold([("us.zoom.xos", input: true, output: true),
                                          ("com.google.Chrome.helper", input: nil, output: true)]))
        XCTAssertNil(CallMicHolders.fold([("us.zoom.xos", input: true, output: nil)]))
    }

    /// Review I46-3-4 #4: a process whose app could not be read may be the call's; taken as no call, a live call
    /// would read as let go. A tool with no app at all (an empty id, as a command-line tool has) is no call.
    func testAProcessWhoseAppCouldNotBeReadMakesTheReadUnknown() {
        XCTAssertNil(CallMicHolders.fold([("us.zoom.xos", input: true, output: true), (nil, input: true, output: true)]))
        XCTAssertEqual(CallMicHolders.fold([("us.zoom.xos", input: true, output: true),
                                            ("", input: true, output: true)])?.input, ["us.zoom.xos"])
    }

    /// A silent process adds nothing to the read whatever its app (review I46-3-4 #4: only an active one may be the
    /// call's); its flags unread, it may be active.
    func testASilentProcessWhoseAppCouldNotBeReadChangesNothing() {
        let read = CallMicHolders.fold([("us.zoom.xos", input: true, output: true), (nil, input: false, output: false)])
        XCTAssertEqual(read?.input, ["us.zoom.xos"])
        XCTAssertEqual(read?.output, ["us.zoom.xos"])
        XCTAssertNil(CallMicHolders.fold([("us.zoom.xos", input: true, output: true), (nil, input: false, output: true)]))
        XCTAssertNil(CallMicHolders.fold([("us.zoom.xos", input: true, output: true), (nil, input: nil, output: false)]))
    }

    func testProcessesThatAreNoCallSurfaceDoNotSpoilTheRead() {
        let read = CallMicHolders.fold([("com.metawhisp.app", input: nil, output: nil),
                                        ("", input: true, output: true),
                                        ("com.google.Chrome.helper", input: false, output: true),
                                        ("us.zoom.xos", input: true, output: true)])
        XCTAssertEqual(read?.input, ["us.zoom.xos"])
        XCTAssertEqual(read?.output, ["com.google.chrome", "us.zoom.xos"])
    }

    // MARK: - When a call app let go of its call

    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
    /// One tick: `input` holds the microphone, `output` plays sound.
    private func tick(_ mic: inout CallMicState, _ s: TimeInterval, input: Set<String> = [], output: Set<String> = []) {
        mic.observe(input: input, output: output, at: at(s))
    }

    func testAZoomCallIsItsFirstCallWhileItHoldsTheMic() {
        var mic = CallMicState()
        tick(&mic, 0, input: ["us.zoom.xos"], output: ["us.zoom.xos"])
        XCTAssertEqual(mic.nativeIdentities, ["app:us.zoom.xos#1"])
        tick(&mic, 60, input: ["us.zoom.xos"], output: ["us.zoom.xos"])
        XCTAssertEqual(mic.nativeIdentities, ["app:us.zoom.xos#1"])
    }

    func testTakingTheMicAgainAfterLettingGoOfTheCallIsTheNextCall() {
        for app in ["us.zoom.xos", "com.microsoft.teams2", "com.apple.facetime"] {
            var mic = CallMicState()
            tick(&mic, 0, input: [app], output: [app])
            for s in 1...10 { tick(&mic, TimeInterval(s)) }
            XCTAssertEqual(mic.nativeIdentities, [], app)
            tick(&mic, 11, input: [app], output: [app])
            XCTAssertEqual(mic.nativeIdentities, ["app:\(app)#2"], app)
        }
    }

    func testABriefGapIsTheSameCall() {
        // A headset connecting restarts the app's audio for a second or two; that is no call ending.
        var mic = CallMicState()
        tick(&mic, 0, input: ["us.zoom.xos"], output: ["us.zoom.xos"])
        tick(&mic, 1)
        tick(&mic, 2)
        tick(&mic, 3, input: ["us.zoom.xos"], output: ["us.zoom.xos"])
        XCTAssertEqual(mic.nativeIdentities, ["app:us.zoom.xos#1"])
        XCTAssertFalse(mic.letGo("us.zoom.xos", since: at(0)))
    }

    func testAMutedCallIsNotLetGo() {
        // Muted: the app stops taking the mic but still plays the others; the call goes on.
        var mic = CallMicState()
        tick(&mic, 0, input: ["com.google.chrome"], output: ["com.google.chrome"])
        for s in 1...30 { tick(&mic, TimeInterval(s), output: ["com.google.chrome"]) }
        XCTAssertFalse(mic.letGo("com.google.chrome", since: at(0)))
        tick(&mic, 31, input: ["us.zoom.xos"], output: ["us.zoom.xos"])
        var zoom = CallMicState()
        tick(&zoom, 0, input: ["us.zoom.xos"], output: ["us.zoom.xos"])
        for s in 1...30 { tick(&zoom, TimeInterval(s), output: ["us.zoom.xos"]) }
        tick(&zoom, 31, input: ["us.zoom.xos"], output: ["us.zoom.xos"])
        XCTAssertEqual(zoom.nativeIdentities, ["app:us.zoom.xos#1"])
    }

    func testBrowsersGetNoAppIdentity() {
        var mic = CallMicState()
        tick(&mic, 0, input: ["com.google.chrome"], output: ["com.google.chrome"])
        XCTAssertEqual(mic.nativeIdentities, [])
    }

    func testLetGoCountsOnlyAStretchThatBeganAfterTheMoment() {
        var mic = CallMicState()
        tick(&mic, 0, input: ["com.google.chrome"], output: ["com.google.chrome"])
        tick(&mic, 5, input: ["com.google.chrome"], output: ["com.google.chrome"])
        XCTAssertFalse(mic.letGo("com.google.chrome", since: at(5)))
        for s in 6...9 { tick(&mic, TimeInterval(s)) }
        XCTAssertTrue(mic.letGo("com.google.chrome", since: at(5)))
        // Taking the mic again (the next call's waiting room) does not undo that the call was let go…
        tick(&mic, 10, input: ["com.google.chrome"], output: ["com.google.chrome"])
        XCTAssertTrue(mic.letGo("com.google.chrome", since: at(5)))
        // …but a stretch before the moment asked about does not count.
        XCTAssertFalse(mic.letGo("com.google.chrome", since: at(10)))
    }

    func testAnAppIsActiveWhileItTakesTheMicOrPlaysSound() {
        var mic = CallMicState()
        XCTAssertFalse(mic.isActive("us.zoom.xos"))
        tick(&mic, 0, input: ["us.zoom.xos"])
        XCTAssertTrue(mic.isActive("us.zoom.xos"))
        tick(&mic, 1, output: ["us.zoom.xos"])
        XCTAssertTrue(mic.isActive("us.zoom.xos"))
        tick(&mic, 2)
        XCTAssertFalse(mic.isActive("us.zoom.xos"))
    }

    func testAnAppPlaysSoundOnlyWhileItsOutputRuns() {
        var mic = CallMicState()
        tick(&mic, 0, input: ["com.google.chrome"])
        XCTAssertFalse(mic.isPlaying("com.google.chrome"))
        tick(&mic, 1, input: ["com.google.chrome"], output: ["com.google.chrome"])
        XCTAssertTrue(mic.isPlaying("com.google.chrome"))
        tick(&mic, 2, input: ["com.google.chrome"])
        XCTAssertFalse(mic.isPlaying("com.google.chrome"))
    }

    func testAnAppNeverSeenWasNeverLetGo() {
        let mic = CallMicState()
        XCTAssertFalse(mic.letGo("us.zoom.xos", since: at(0)))
    }
}
