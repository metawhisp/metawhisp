import XCTest
@testable import MetaWhisp

/// ITER-084 — the brain's errand in the window the user is looking at, with a scripted model and a window kept in
/// memory: a reply opened, written and left for the user to send; sent only when the user's own words asked; the
/// errand ends the moment the user leaves the window; no browser is ever asked.
@MainActor
final class AgentRunWindowModeTests: XCTestCase {
    /// A mail window: the message, Reply and Send; pressing Reply opens an empty reply field.
    final class MailWindow: WindowDriver {
        var front: pid_t
        let pid: pid_t
        var replyOpen = false
        var reply = ""
        private(set) var pressed: [String] = []
        private(set) var returns = 0
        var url = "https://mail.example.com/#inbox/42"
        var shownTitle = "Deck for Friday"
        /// Before the look with this number (1-based), the user goes to this app.
        var userLeavesAt: (look: Int, to: pid_t)?
        private(set) var looks = 0
        var emptyLooks = 0
        var emptyWindowMenus: [String] = []
        var shownMenus: [String] = []
        private(set) var menuActions: [[String]] = []
        var shortcutPaths: [String: [String]] = [:]
        private(set) var shortcutLookups: [WindowKeyStroke] = []
        private(set) var menuRequiredShortcuts: [WindowKeyStroke?] = []
        var nativeWindowAppearsAfterMenuLook = false
        var identityChangesAtCheck: Int?
        private var identityChecks = 0
        private(set) var fieldReads = 0
        var accessibilityTrusted = true
        var appToOpen: WindowTarget?
        var userInteractsDuringOpen = false
        var cannotConfirmOpenedWindow = false
        private(set) var openedApps: [String] = []
        private(set) var keyStrokes: [WindowKeyStroke] = []
        var userInteractsDuringKey = false
        private var keyAttempted = false
        var desktopWindows: [Int: WindowDestination] = [:]
        var videoDocument: String?
        var videoWindowHidden = false
        var videoChangesBeforeFocus = false
        var videoSwitchesToSameURLBeforeFocus = false
        var videoFailsToStart = false
        var unconfirmedPlaybackPress = false
        var videoReportsTime = false
        var nativeTimelineFrozen = false
        var extraElapsedClocks = 0
        var extraVideoSlider: String?
        var extraVideoSliderMoves = false
        var videoUsesNamedAction = false
        var videoUsesVisualLabel = false
        var visualStateChangesBeforePress = false
        var visualStateStaysPausedAfterPress = false
        var visualReadCount = 0
        var videoNotice: String?
        var videoRegion: String?
        var observedVideoRegion: UserWindowRef?
        var replacesPlaybackTimeline = false
        var movesPlaybackTimelineToAnotherRegion = false
        private var playbackPosition = 10.0
        private var videoArea = UserWindowRef(element: AXUIElementCreateApplication(41))
        private(set) var playing = false
        private(set) var previews: [Int] = []
        var userInteractsDuringFocus = false
        private(set) var focusedIDs: [Int] = []
        private(set) var pressOrigins: [WindowPressOrigin] = []
        var identityChangesWhenTyped = false
        var changedTextAtLook: (look: Int, text: String)?
        /// The app's focused window; before the look with this number, the user goes to another window of the app.
        var focused = UserWindowRef(element: AXUIElementCreateApplication(1))
        private var attachedSheet: UserWindowRef?
        private var systemDialogShown = false
        var userSwitchesWindowAt: Int?
        /// The app's windows; pressing Reply may open a new one, or the user may go to another one right after.
        var windowList = [UserWindowRef(element: AXUIElementCreateApplication(1)),
                          UserWindowRef(element: AXUIElementCreateApplication(2))]
        enum AfterReply {
            case staysHere, opensANewWindow, opensANewWindowWithoutDocument, focusReturnsToOrigin,
                 opensUntitledNativeWindow, opensUntitledWindowWithUnexpectedWebContent, opensUntitledWindowWithUnreadableWebArea,
                 userGoesToAnotherWindow, opensAnotherApp, opensAttachedSheet, opensSystemDialog
        }
        var afterReply = AfterReply.staysHere
        var userInteractsDuringReply = false

        init(pid: pid_t) { self.pid = pid; front = pid }

        private var controls: [(name: String, field: Bool)] {
            if url == videoDocument {
                return [(videoUsesVisualLabel ? "" : (playing ? "Pausar" : "Reproducir"), false)] + (videoReportsTime ?
                    [("Selected video time", false), ("Pause other video", false)] : [])
                    + (extraVideoSlider.map { [($0, false)] } ?? [])
                    + (0..<extraElapsedClocks).map { ("Elapsed clock \($0 + 1)", false) }
            }
            return (replyOpen ? [("Message body", true)] : []) + [("Reply", false), ("Send", false), ("", false)]
                + (attachedSheet == nil ? [] : [("Back", false)])
        }

        func look(_ target: WindowTarget, window: UserWindowRef?) async -> WindowLook? {
            looks += 1
            if let change = changedTextAtLook, change.look == looks { reply = change.text }
            if let leave = userLeavesAt, leave.look == looks { front = leave.to }
            if userSwitchesWindowAt == looks { focused = UserWindowRef(element: AXUIElementCreateApplication(2)) }
            let roster = desktopWindows.values.map {
                BrainWindow(id: $0.record.id, app: $0.target.app, title: $0.record.title,
                            current: !target.menuOnly && $0.target.pid == front,
                            onScreen: !videoWindowHidden, monitorIndex: videoDocument == nil ? nil : 2)
            }
            if target.menuOnly || looks <= emptyLooks {
                var page = ObservedPage(url: url, title: target.menuOnly ? target.app : "Fixture", truncated: false,
                                        flags: .none, elements: [])
                page.menus = emptyWindowMenus
                page.windows = roster
                return WindowLook(page: page, handles: [:], fullText: "", desktopWindows: desktopWindows)
            }
            var elements: [ObservedElement] = []
            var handles: [Int: WindowHandle] = [:]
            for (place, control) in controls.enumerated() {
                let role: String
                if control.field { role = "textbox" }
                else if control.name == "Selected video time" { role = videoUsesNamedAction ? "timer" : "slider" }
                else if control.name == extraVideoSlider { role = "slider" }
                else if control.name.hasPrefix("Elapsed clock ") { role = "timer" }
                else if videoUsesNamedAction && url == videoDocument && place == 0 { role = "action" }
                else { role = "button" }
                elements.append(ObservedElement(index: place + 1, key: place + 1, role: role,
                                                name: control.name, text: control.field ? "" : control.name, href: nil,
                                                inputType: nil, heading: nil, region: .main, inViewport: true,
                                                context: url == videoDocument ? videoRegion : nil,
                                                formAction: nil, formMethod: nil, formSubmitLabel: nil, options: nil,
                                                checked: nil, value: control.field ? reply : nil))
                let namedVideo = url == videoDocument && videoRegion != nil
                let timeline = namedVideo && control.name == "Selected video time"
                    ? AXUIElementCreateApplication(43) : nil
                handles[place + 1] = WindowHandle(element: timeline, id: place + 1,
                                                  playbackRegion: namedVideo ? observedVideoRegion ?? videoArea : nil)
            }
            let text = playing && url == videoDocument ? videoNotice ?? "" : "Hi Andrew, could you send me the deck before Friday? Thanks, Charlie"
            var page = ObservedPage(url: url, title: shownTitle, truncated: false, flags: .none, elements: elements, text: text)
            page.windows = roster
            page.menus = shownMenus
            return WindowLook(page: page, handles: handles, fullText: page.text, desktopWindows: desktopWindows,
                              hasWebArea: afterReply == .opensUntitledWindowWithUnreadableWebArea && !pressed.isEmpty)
        }

        private func name(_ handle: WindowHandle) -> String { controls[handle.id - 1].name }

        func runs(_ target: WindowTarget) -> Bool { true }
        func focusedWindow(of target: WindowTarget) async -> UserWindowRef? { focused }
        func focusedComputerSurface(of target: WindowTarget) async -> UserWindowRef? {
            systemDialogShown ? nil : attachedSheet ?? focused
        }
        func menuOnlyAvailable(_ target: WindowTarget) async -> Bool {
            target.menuOnly && front == target.pid && !(nativeWindowAppearsAfterMenuLook && looks > 0)
        }
        func windows(of target: WindowTarget) async -> [UserWindowRef] { windowList }
        func document(of window: UserWindowRef?, in target: WindowTarget) async -> String? {
            if afterReply == .opensUntitledWindowWithUnexpectedWebContent, !pressed.isEmpty { return nil }
            return url.hasPrefix("app:") ? shownTitle : url
        }
        func frontmost() -> pid_t? { front }
        func appName(of pid: pid_t) -> String? { pid == self.pid + 2 ? "Browser" : nil }
        private(set) var foregroundRequests: [pid_t] = []
        var userInteractedDuringPlanning = false
        var userInteractsDuringFocusRecovery = false
        var changesDocumentDuringFocusRecovery = false

        func bringForward(_ pid: pid_t) async -> Bool {
            foregroundRequests.append(pid)
            front = pid
            if userInteractsDuringFocusRecovery { userInteractedDuringPlanning = true }
            if changesDocumentDuringFocusRecovery { url = "https://media.example/a-different-page" }
            return true
        }
        func userInteracted(since start: TimeInterval) -> Bool {
            userInteractedDuringPlanning
                || (userInteractsDuringOpen && !openedApps.isEmpty) || (userInteractsDuringKey && keyAttempted)
                || (userInteractsDuringFocus && !focusedIDs.isEmpty)
                || (userInteractsDuringReply && !pressed.isEmpty)
        }
        func openApp(named name: String, from target: WindowTarget, startedAt: TimeInterval) async -> WindowTarget? {
            guard let appToOpen, appToOpen.app == name, let opened = appToOpen.window else { return nil }
            openedApps.append(name)
            front = appToOpen.pid
            focused = opened
            windowList = [opened]
            url = "app:" + (appToOpen.bundleID ?? "unknown")
            replyOpen = true
            return cannotConfirmOpenedWindow ? nil : appToOpen
        }
        func chooseMenu(_ path: WindowMenuPath, from origin: WindowPressOrigin) async -> PressOutcome {
            menuActions.append(path.titles)
            menuRequiredShortcuts.append(path.requiredShortcut)
            return ["Next", "Find"].contains(path.titles.last ?? "")
                ? .pressed(direct: true) : .notPressed("the menu item could not be found.")
        }
        func resolveMenuShortcut(_ key: WindowKeyStroke, from origin: WindowPressOrigin) async -> WindowMenuPath? {
            shortcutLookups.append(key)
            guard let paths = shortcutPaths[key.unicode ?? ""], paths.count == 1 else { return nil }
            return WindowMenuPath(paths[0], requiredShortcut: key)
        }
        func previewWindow(_ destination: WindowDestination) async -> WindowPreview? {
            previews.append(destination.record.id)
            guard let videoDocument, let window = destination.target.window else { return nil }
            return WindowPreview(window: window, webArea: videoArea, document: videoDocument, title: destination.record.title,
                                 labels: [playing ? "Pausar" : "Reproducir"])
        }
        func matchesPreview(_ preview: WindowPreview) async -> Bool {
            preview.webArea == videoArea && preview.document == url
        }

        func playbackSample(_ timeline: WindowHandle, control: WindowHandle, in target: WindowTarget,
                            matching group: UserWindowRef?, within region: UserWindowRef?) async -> WindowPlaybackSample? {
            let extraSlider = extraVideoSlider != nil && timeline.id == 4
            let firstClock = extraVideoSlider == nil ? 4 : 5
            let companion = extraElapsedClocks > 0 && timeline.id == firstClock && region == videoArea
            guard videoReportsTime, timeline.id == 2 || extraSlider || companion, control.id == 1 else { return nil }
            let currentRegion = playing && movesPlaybackTimelineToAnotherRegion
                ? UserWindowRef(element: AXUIElementCreateApplication(53)) : videoArea
            let context = WindowPlaybackSample.Context(webArea: videoArea, address: url, region: currentRegion)
            if extraSlider, !extraVideoSliderMoves {
                // A volume or speed slider of the same player keeps its own value whatever the video does.
                return WindowPlaybackSample(timeline: UserWindowRef(element: AXUIElementCreateApplication(45)),
                                            group: videoArea, range: 0...1, position: 0.8, context: context)
            }
            if playing, !nativeTimelineFrozen || companion { playbackPosition += 0.5 }
            let timelineID: pid_t = companion ? 46 : (extraSlider ? 45 : (playing && replacesPlaybackTimeline ? 44 : 43))
            return WindowPlaybackSample(timeline: UserWindowRef(element: AXUIElementCreateApplication(timelineID)),
                                        group: videoArea, range: companion ? nil : 0...120,
                                        position: nativeTimelineFrozen && !companion ? 10 : playbackPosition, context: context)
        }
        /// The player shows its controls only on screen, in a language the code has no word of.
        func visualPlayback(from origin: WindowPressOrigin, buttons: [WindowHandle], timelines: [WindowHandle],
                            find: WindowVisualPlayback.Find) async -> WindowVisualSight? {
            guard videoUsesVisualLabel, buttons.contains(where: { $0.id == 1 }),
                  timelines.contains(where: { $0.id == 2 }) else { return nil }
            let label = playing && !visualStateStaysPausedAfterPress ? "一時停止" : "再生"
            let clock = String(format: "0:%02d / 2:00", Int(playbackPosition))
            let blocks = [
                ScreenOCR.Block(text: label, x: 0.15, y: 0.2, width: 0.06, height: 0.035, confidence: 1),
                ScreenOCR.Block(text: clock, x: 0.23, y: 0.2, width: 0.12, height: 0.035, confidence: 1),
            ]
            let bounds = CGRect(x: -1200, y: -90, width: 1000, height: 800)
            let player: WindowVisualPlayback?
            switch find {
            case .labels: return .labels(WindowVisualPlayback.candidates(blocks, window: bounds, viewport: bounds))
            case .named(let name): player = WindowVisualPlayback.read(blocks, window: bounds, viewport: bounds, named: name)
            case .sameControl(let earlier): player = WindowVisualPlayback.read(blocks, window: bounds, viewport: bounds, at: earlier)
            }
            visualReadCount += 1
            if visualStateChangesBeforePress && visualReadCount >= 2 { return nil }
            return player.map { .controls(WindowVisualControls(player: $0, webArea: videoArea, button: 1, timeline: 2)) }
        }

        func focusWindow(_ destination: WindowDestination, from source: WindowSurface,
                         startedAt: TimeInterval) async -> WindowTarget? {
            guard source.matchesForWindowSwitch(focused: focused, confirmsMenuOnly: !nativeWindowAppearsAfterMenuLook) else {
                return nil
            }
            focusedIDs.append(destination.record.id)
            guard let selected = destination.target.window else { return nil }
            front = destination.target.pid
            focused = selected
            windowList = [selected]
            if let videoDocument {
                var opened = destination.target
                url = videoChangesBeforeFocus ? "https://media.example/another-clip" : videoDocument
                if videoSwitchesToSameURLBeforeFocus {
                    videoArea = UserWindowRef(element: AXUIElementCreateApplication(42))
                }
                opened.document = url
                return opened
            }
            url = "app:" + (destination.target.bundleID ?? "unknown")
            return destination.target
        }
        func matchesIdentity(_ handle: WindowHandle) async -> Bool {
            identityChecks += 1
            return identityChecks < (identityChangesAtCheck ?? .max) && (!identityChangesWhenTyped || reply.isEmpty)
        }
        func pressKey(_ key: WindowKeyStroke, in target: WindowTarget, on page: ObservedPage,
                      startedAt: TimeInterval) async -> PressOutcome {
            keyAttempted = true
            guard !userInteractsDuringKey else { return .notPressed("the window changed.") }
            let player = WindowKeyFocus(role: "AXWebArea", editable: false, protected: false)
            guard WindowKeyRails.permits(key, focus: player, address: page.url) else {
                return .notPressed("that key is left to the user.")
            }
            keyStrokes.append(key)
            return .pressed()
        }
        func text(of handle: WindowHandle) async -> String? {
            fieldReads += 1
            return reply
        }
        func paste(_ part: String, at range: NSRange, into handle: WindowHandle, expecting before: String) async
            -> PasteOutcome {
            guard front == (openedApps.isEmpty ? pid : appToOpen?.pid), reply == before else { return .notSent }
            reply = (reply as NSString).replacingCharacters(in: range, with: part)
            return .sent(landed: true)
        }
        /// Presses whatever it is asked to — the run's own checks are what keep a press from going where the user
        /// is not.
        func press(_ handle: WindowHandle, of pid: pid_t, following origin: WindowPressOrigin?) async -> PressOutcome {
            if let origin { pressOrigins.append(origin) }
            pressed.append(name(handle))
            if name(handle) == "Reproducir" || (videoUsesVisualLabel && origin?.visualWebArea == videoArea && handle.id == 1) {
                if !videoFailsToStart { playing = true }
                if unconfirmedPlaybackPress { return .unconfirmedAfterPress }
            }
            if name(handle) == "Back", let origin {
                attachedSheet = nil
                var destination = origin.target
                destination.window = focused
                destination.document = url
                return .pressed(transition: destination, direct: true)
            }
            if name(handle) == "Reply" {
                replyOpen = true
                switch afterReply {
                case .staysHere: break
                case .opensANewWindow, .opensANewWindowWithoutDocument, .focusReturnsToOrigin:
                    let opened = UserWindowRef(element: AXUIElementCreateApplication(3))
                    windowList.append(opened)
                    if afterReply != .focusReturnsToOrigin { focused = opened }
                    if let origin {
                        var destination = origin.target
                        destination.window = opened
                        destination.document = afterReply == .opensANewWindowWithoutDocument ? nil : url
                        return .pressed(transition: destination, direct: true)
                    }
                case .opensUntitledNativeWindow, .opensUntitledWindowWithUnexpectedWebContent,
                     .opensUntitledWindowWithUnreadableWebArea:
                    if let origin {
                        let opened = UserWindowRef(element: AXUIElementCreateApplication(3))
                        windowList.append(opened)
                        focused = opened
                        var destination = origin.target
                        destination.window = opened
                        destination.document = ""
                        shownTitle = ""
                        url = afterReply == .opensUntitledWindowWithUnexpectedWebContent
                            ? "https://other.invalid/" : "app:com.example.mail"
                        return .pressed(transition: destination, direct: true)
                    }
                case .userGoesToAnotherWindow:
                    focused = windowList[1]
                    if origin != nil { return .unconfirmedAfterPress }
                case .opensAnotherApp:
                    front = pid + 2
                case .opensAttachedSheet, .opensSystemDialog:
                    if let origin {
                        let sheet = UserWindowRef(element: AXUIElementCreateApplication(3))
                        attachedSheet = sheet
                        systemDialogShown = afterReply == .opensSystemDialog
                        var destination = origin.target
                        destination.window = sheet
                        destination.document = url
                        return .pressed(transition: destination, direct: true)
                    }
                }
            }
            return .pressed(direct: origin != nil)
        }
        func pressReturn(in handle: WindowHandle, expecting text: String, of pid: pid_t) async -> Bool {
            guard reply == text else { return false }
            returns += 1
            return true
        }
        func scroll(down: Bool, pages: Double, in pid: pid_t) async {}
    }

    /// The model: first what the user's words allow, then the steps by the step state, then the check's verdict.
    final class WindowBrain: Brain {
        let allows: String
        private var steps: [(String) -> String]
        private(set) var states: [String] = []
        private(set) var askedAuthority: [String] = []
        var requiredFinalControl: String?
        var judgeClassifiesResume = false
        var judgePlaybackState = "playing_requested_video"
        var requiredPlaybackNotice: String?
        var requiredPlaybackRegion: String?

        init(allows: String, _ steps: [(String) -> String]) {
            self.allows = allows
            self.steps = steps
        }

        func think(_ messages: [CDPValue], tools: [CDPValue]) async throws -> ProLLMClient.Outcome {
            let system = messages.first?["content"]?.string ?? ""
            if tools.isEmpty {
                if system == AgentRun.WindowAuthority.instruction {
                    askedAuthority.append(messages.last?["content"]?.string ?? "")
                    return Self.text(allows)
                }
                let report = messages.last?["content"]?.string ?? ""
                if let requiredPlaybackRegion {
                    let evidence = report.components(separatedBy: "<selected_player>").dropFirst().first?
                        .components(separatedBy: "</selected_player>").first ?? ""
                    XCTAssertTrue(evidence.contains(requiredPlaybackRegion), "Selected-player evidence omitted the actual region")
                }
                let final = report.components(separatedBy: "<final_page>").last ?? ""
                if let requiredPlaybackNotice { XCTAssertTrue(final.contains(requiredPlaybackNotice)) }
                if let requiredFinalControl, !final.contains(requiredFinalControl) {
                    return Self.text(#"{"reasoning":"Playback did not change","verdict":false,"failure_reason":"Playback could not be confirmed.","video_resume_requested":\#(judgeClassifiesResume)}"#)
                }
                return Self.text(#"{"reasoning":"r","verdict":true,"failure_reason":"","video_resume_requested":\#(judgeClassifiesResume),"video_resume_state":"\#(judgePlaybackState)"}"#)
            }
            let state = messages.last?["content"]?.string ?? ""
            states.append(state)
            let actions = steps.isEmpty ? #"[{"done": {"text": "Wrote the reply; it is ready to send.", "success": true}}]"#
                : steps.removeFirst()(state)
            let arguments = #"{"evaluation_previous_goal": "e", "memory": "m", "next_goal": "n", "action": \#(actions)}"#
            return .answered(.init(text: "", toolCalls: [.init(id: "c", name: "AgentOutput", arguments: arguments)],
                                   finishReason: "tool_calls", inputTokens: 10, outputTokens: 10, costUSD: 0))
        }

        static func text(_ text: String) -> ProLLMClient.Outcome {
            .answered(.init(text: text, toolCalls: [], finishReason: "stop", inputTokens: 1, outputTokens: 1, costUSD: 0))
        }
    }

    final class CountsCalls: BrowserBridge {
        private(set) var calls = 0
        func openTab(_ url: URL) async throws -> BrowserTab { calls += 1; throw NoBrowser.None() }
        func isLoading(_ tab: BrowserTab) async throws -> Bool { calls += 1; return false }
        func run(_ javascript: String, in tab: BrowserTab) async throws -> String { calls += 1; return "" }
        func runAwaiting(_ javascript: String, in tab: BrowserTab) async throws -> String { calls += 1; return "" }
        func closeTab(_ tab: BrowserTab) async throws { calls += 1 }
    }

    private let pid: pid_t = 4_242

    private func run(_ brain: WindowBrain, window: MailWindow, words: String, irreversible: Double = 0.9,
                     browser: (any BrowserBridge)? = nil, computer: Bool = false, menuOnly: Bool = false,
                     hasCapturedDocument: Bool = true, playbackChoice: PlaybackChoice? = nil,
                     visiblePlayback: Bool = false) throws -> AgentRun {
        var parts = AgentRun.Collaborators(bridge: browser ?? NoBrowser(), engine: ScriptedEngine(choice: { _ in
            ChooseAnswer(candidateID: "", confidence: 0, goalMet: nil, usage: nil)
        }, irreversible: { action in action.target?.name == "Send" ? irreversible : 0.05 }), writer: nil, sheet: nil,
           confirm: { _ in nil }, log: { _ in })
        parts.brain = brain
        let target = WindowTarget(pid: pid, launched: nil, bundleID: "com.example.mail", app: "Mail",
                                  window: menuOnly ? nil : window.focused,
                                  document: hasCapturedDocument ? window.url : nil, menuOnly: menuOnly,
                                  playbackChoice: playbackChoice, visiblePlayback: visiblePlayback)
        parts.place = computer ? .computer(target) : .window(target)
        parts.windowDriver = window
        parts.userWords = words
        let plan = try XCTUnwrap(AgentPlan(goal: words, requirements: [.init(id: "r1", text: "Reply", kind: .action)],
                                           answerExpected: false))
        return AgentRun(goal: words, planner: FixedPlanner(plan: plan), errandID: UUID(), collaborators: parts,
                        startPage: URL(string: "https://unused.test/")!)
    }

    private static func index(_ name: String, _ state: String) -> Int { AgentRunBrainModeTests.index(of: name, in: state) }

    private static let replyThenSend: [(String) -> String] = [
        { #"[{"click": {"index": \#(index("Reply", $0))}}]"# },
        { #"[{"input": {"index": \#(index("Message body", $0)), "text": "Hi Charlie, here it is.\nAndrew"}}, "#
            + #"{"click": {"index": \#(index("Send", $0))}}]"# },
    ]

    /// «Read the mail and write a reply»: Reply pressed, the reply written, Send left to the user; no browser asked.
    func testAReplyIsWrittenAndLeftForTheUserToSend() async throws {
        let window = MailWindow(pid: pid)
        let browser = CountsCalls()
        let brain = WindowBrain(allows: #"{"send": false, "details": false}"#, Self.replyThenSend)
        let outcome = await try run(brain, window: window, words: "read the mail and write a reply", browser: browser)
            .run { _ in }
        XCTAssertEqual(window.pressed, ["Reply"], "Send is the user's: they asked only to write")
        XCTAssertEqual(window.reply, "Hi Charlie, here it is.\nAndrew")
        XCTAssertEqual(outcome.ending, .done)
        XCTAssertEqual(brain.askedAuthority, ["read the mail and write a reply"], "read from the user's own words")
        XCTAssertTrue(brain.states.last?.contains("it is left to the user") == true)
        XCTAssertEqual(browser.calls, 0, "a window errand asks no browser anything")
        XCTAssertTrue(brain.states.first?.contains("<window_state>\nApp: Mail") == true)
    }

    /// «Write a reply and send it»: the same, and Send pressed.
    func testWhenTheUserAskedToSendItIsSent() async throws {
        let window = MailWindow(pid: pid)
        let brain = WindowBrain(allows: #"{"send": true, "details": false}"#, Self.replyThenSend)
        _ = await try run(brain, window: window, words: "write a reply and send it").run { _ in }
        XCTAssertEqual(window.pressed, ["Reply", "Send"])
    }

    func testComputerOpenAppUsesTheNewWindowAndStopsOnUserInput() async throws {
        for userInteracts in [false, true] {
            let window = MailWindow(pid: pid)
            window.appToOpen = WindowTarget(pid: pid + 1, launched: nil, bundleID: "com.example.notes", app: "Notes",
                                            window: UserWindowRef(element: AXUIElementCreateApplication(2)),
                                            document: "Deck for Friday")
            window.userInteractsDuringOpen = userInteracts
            let brain = WindowBrain(allows: "{}", [
                { _ in #"[{"open_app":{"name":"Notes"}},{"click":{"index":1}}]"# },
                { #"[{"input":{"index": \#(Self.index("Message body", $0)),"text":"A note"}}]"# },
                { _ in #"[{"done":{"text":"Finished.","success":false}}]"# },
            ])
            let errand = try run(brain, window: window, words: "open Notes and write a note", computer: true)
            _ = await errand.run { _ in }
            XCTAssertEqual(window.openedApps, ["Notes"])
            XCTAssertTrue(window.pressed.isEmpty, "do not reuse the old indexes after changing apps")
            if userInteracts {
                XCTAssertTrue(window.reply.isEmpty)
                XCTAssertTrue(errand.record.told?.contains("you used the keyboard or mouse") == true)
            } else {
                XCTAssertEqual(window.reply, "A note")
                XCTAssertTrue(brain.states.dropFirst().first?.contains("App: Notes") == true)
            }
        }
    }

    func testOpenAppFailureReportsTheUnconfirmedWindowAfterActivation() async throws {
        let window = MailWindow(pid: pid)
        window.appToOpen = WindowTarget(pid: pid + 1, launched: nil, bundleID: "com.example.notes", app: "Notes",
                                        window: UserWindowRef(element: AXUIElementCreateApplication(2)))
        window.cannotConfirmOpenedWindow = true
        let brain = WindowBrain(allows: "{}", [{ _ in #"[{"open_app":{"name":"Notes"}}]"# }])
        let errand = try run(brain, window: window, words: "open Notes", computer: true)
        let result = await errand.run { _ in }
        XCTAssertEqual(result.ending, .notFinished)
        XCTAssertTrue(errand.record.told?.contains("could not confirm the new window") == true)
    }

    func testComputerPlayerKeyRunsAloneAndReturnStaysWithTheUser() async throws {
        let window = MailWindow(pid: pid)
        window.url = "https://www.youtube.com/watch?v=fixture"
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"press_key":{"keys":"K"}},{"click":{"index":1}}]"# },
            { _ in #"[{"press_key":{"keys":"Return"}}]"# },
            { _ in #"[{"done":{"text":"Finished.","success":true}}]"# },
        ])
        let errand = try run(brain, window: window, words: "pause the video", computer: true)
        _ = await errand.run { _ in }
        XCTAssertEqual(window.keyStrokes, [try XCTUnwrap(WindowKeyStroke("K"))])
        XCTAssertTrue(window.pressed.isEmpty, "refresh the observation before using another index")
        XCTAssertTrue(brain.states.last?.contains("left to the user") == true)
    }

    func testComputerStopsWhenTheUserIntervenesBeforeTheShortcut() async throws {
        let window = MailWindow(pid: pid)
        window.url = "https://www.youtube.com/watch?v=fixture"
        window.userInteractsDuringKey = true
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"press_key":{"keys":"K"}}]"# },
            { _ in #"[{"click":{"index":1}}]"# },
        ])
        let errand = try run(brain, window: window, words: "pause the video", computer: true)
        let result = await errand.run { _ in }
        XCTAssertEqual(result.ending, .notFinished)
        XCTAssertEqual(brain.states.count, 1)
        XCTAssertTrue(window.keyStrokes.isEmpty)
    }

    func testComputerTakesOnlyAnObservedWindowAndStopsOnUserInput() async throws {
        for (id, takeover) in [(37, false), (37, true), (99, false)] {
            let window = MailWindow(pid: pid)
            let destination = WindowTarget(pid: pid + 1, launched: nil, bundleID: "com.example.notes", app: "Notes",
                                           window: UserWindowRef(element: AXUIElementCreateApplication(2)),
                                           document: "Deck for Friday")
            let record = WindowInventory.Record(id: 37, pid: destination.pid,
                                                bounds: CGRect(x: 30, y: 50, width: 800, height: 450),
                                                layer: 0, title: "A note")
            window.desktopWindows = [37: WindowDestination(record: record, target: destination)]
            window.userInteractsDuringFocus = takeover
            let brain = WindowBrain(allows: "{}", [
                { _ in #"[{"focus_window":{"window":\#(id)}},{"click":{"index":1}}]"# },
                { _ in #"[{"done":{"text":"Finished.","success":true}}]"# },
            ])
            let errand = try run(brain, window: window, words: "focus the Notes window", computer: true)
            _ = await errand.run { _ in }
            XCTAssertEqual(window.focusedIDs, id == 37 ? [37] : [])
            if takeover {
                XCTAssertTrue(errand.record.told?.contains("used the keyboard or mouse") == true)
                XCTAssertTrue(window.pressed.isEmpty)
            } else if id == 37 {
                XCTAssertTrue(window.pressed.isEmpty)
                XCTAssertTrue(brain.states.last?.contains("App: Notes") == true)
            } else {
                XCTAssertTrue(brain.states.last?.contains("choose an observed window") == true)
            }
        }
    }

    func testComputerStopsIfTheSelectedWindowsDocumentIsMissingOrChanged() async throws {
        for document in [nil, "The document before the change"] as [String?] {
            let window = MailWindow(pid: pid)
            let destination = WindowTarget(pid: pid + 1, launched: nil, bundleID: "com.example.notes", app: "Notes",
                                           window: UserWindowRef(element: AXUIElementCreateApplication(2)),
                                           document: document)
            let record = WindowInventory.Record(id: 37, pid: destination.pid,
                                                bounds: CGRect(x: 30, y: 50, width: 800, height: 450),
                                                layer: 0, title: "A note")
            window.desktopWindows = [37: WindowDestination(record: record, target: destination)]
            let brain = WindowBrain(allows: "{}", [
                { _ in #"[{"focus_window":{"window":37}}]"# },
                { _ in #"[{"click":{"index":1}}]"# },
            ])
            let errand = try run(brain, window: window, words: "focus the Notes window", computer: true)
            let outcome = await errand.run { _ in }
            XCTAssertEqual(outcome.ending, .notFinished)
            XCTAssertEqual(window.focusedIDs, [37])
            XCTAssertTrue(window.pressed.isEmpty)
            XCTAssertEqual(brain.states.count, 1)
        }
    }

    func testVisiblePlaybackDoesNotActivateAnOffscreenWindow() async throws {
        let window = videoOnSecondMonitor()
        window.videoWindowHidden = true
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"focus_window":{"window":37}}]"# },
            { _ in #"[{"done":{"text":"No visible video.","success":false}}]"# },
        ])
        let errand = try run(brain, window: window, words: "Play the video", computer: true, visiblePlayback: true)
        let outcome = await errand.run { _ in }
        XCTAssertEqual(outcome.ending, .notFinished)
        XCTAssertTrue(window.focusedIDs.isEmpty)
        XCTAssertTrue(window.pressed.isEmpty)
    }

    func testComputerFindsVideoOnTheOtherMonitorBeforeFocusingAndConfirmsPlayback() async throws {
        let window = videoOnSecondMonitor()
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"inspect_window":{"window":37}}]"# },
            { state in
                XCTAssertEqual(window.front, self.pid, "Preview must leave the current app in front")
                XCTAssertEqual(window.previews, [37])
                XCTAssertTrue(state.contains("monitor 2"))
                XCTAssertTrue(state.contains("Reproducir"))
                guard state.contains("Reproducir") else {
                    return #"[{"done":{"text":"I can't see a player","success":false}}]"#
                }
                return #"[{"focus_window":{"window":37}}]"#
            },
            { #"[{"click":{"index":\#(Self.index("Reproducir", $0))}}]"# },
            { state in
                XCTAssertGreaterThan(Self.index("Pausar", state), 0, "A fresh observation must show playback")
                return #"[{"done":{"text":"The video is playing","success":true}}]"#
            },
        ])
        let errand = try run(brain, window: window, words: "play the video on the second monitor", computer: true)
        let result = await errand.run { _ in }
        XCTAssertEqual(result.ending, .done)
        XCTAssertEqual(window.focusedIDs, [37])
        XCTAssertEqual(window.pressed, ["Reproducir"])
        XCTAssertTrue(window.playing)
        XCTAssertEqual(window.pressOrigins.first?.pointerWindow, window.desktopWindows[37]?.record)
        XCTAssertEqual(window.pressOrigins.first?.pointerAddress, window.videoDocument)
    }

    func testComputerFindsNonYouTubeVideoFromAnEmptyDesktop() async throws {
        let window = videoOnSecondMonitor()
        window.videoReportsTime = true
        window.emptyWindowMenus = ["File"]
        window.url = "app:com.example.mail"
        let brain = WindowBrain(allows: "{}", [
            { state in
                XCTAssertTrue(state.contains("Forest Demo"))
                XCTAssertTrue(state.contains("monitor 2"))
                return #"[{"inspect_window":{"window":37}}]"#
            },
            { state in
                guard state.contains("Reproducir") else {
                    return #"[{"done":{"text":"Player unavailable","success":false}}]"#
                }
                return #"[{"focus_window":{"window":37}}]"#
            },
            { #"[{"play_video":{"button":\#(Self.index("Reproducir", $0)),"timeline":\#(Self.index("Selected video time", $0))}}]"# },
            { _ in #"[{"done":{"text":"Playback started","success":true}}]"# },
        ])
        brain.requiredFinalControl = "Pausar"
        let errand = try run(brain, window: window, words: "play the video", computer: true, menuOnly: true, visiblePlayback: true)
        let result = await errand.run { _ in }
        XCTAssertEqual(result.ending, .done, errand.record.told ?? "")
        XCTAssertEqual(window.previews, [37])
        XCTAssertEqual(window.focusedIDs, [37])
        XCTAssertEqual(window.pressed, ["Reproducir"])
        XCTAssertTrue(window.playing)
    }

    func testSwitchFromAMenuOnlyOriginRequiresPositiveProofOfNoWindow() {
        let window = UserWindowRef(element: AXUIElementCreateApplication(41))
        var source = WindowSurface(pid: pid, launched: nil, window: nil, app: "Desktop")
        XCTAssertFalse(source.matchesForWindowSwitch(focused: nil, confirmsMenuOnly: true))
        source.menuOnly = true
        XCTAssertTrue(source.matchesForWindowSwitch(focused: nil, confirmsMenuOnly: true))
        XCTAssertFalse(source.matchesForWindowSwitch(focused: nil, confirmsMenuOnly: false))
        XCTAssertFalse(source.matchesForWindowSwitch(focused: window, confirmsMenuOnly: false))
    }

    func testComputerDoesNotReadAHiddenWindowOrPressInAChangedTab() async throws {
        for (hidden, sameURL) in [(true, false), (false, false), (false, true)] {
            let window = videoOnSecondMonitor()
            window.videoWindowHidden = hidden
            window.videoChangesBeforeFocus = !hidden && !sameURL
            window.videoSwitchesToSameURLBeforeFocus = sameURL
            let brain = WindowBrain(allows: "{}", [
                { _ in #"[{"inspect_window":{"window":37}}]"# },
                { state in
                    XCTAssertEqual(state.contains("Reproducir"), !hidden)
                    return hidden ? #"[{"done":{"text":"The video is not visible","success":false}}]"#
                        : #"[{"focus_window":{"window":37}}]"#
                },
                { _ in #"[{"click":{"index":1}}]"# },
            ])
            let errand = try run(brain, window: window, words: "play the video", computer: true)
            let result = await errand.run { _ in }
            XCTAssertEqual(result.ending, .notFinished)
            XCTAssertEqual(window.previews, hidden ? [] : [37])
            XCTAssertTrue(window.pressed.isEmpty)
            XCTAssertEqual(brain.states.count, 2)
        }
    }

    func testComputerCanInspectTwoCandidatesAndAskWhichVideoWithoutActing() async throws {
        let window = videoOnSecondMonitor()
        let first = try XCTUnwrap(window.desktopWindows[37])
        let other = WindowInventory.Record(id: 38, pid: first.target.pid, bounds: first.record.bounds.offsetBy(dx: -1_440, dy: 0),
                                           layer: 0, title: "Harbor Demo")
        window.desktopWindows[38] = WindowDestination(record: other, target: first.target)
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"inspect_window":{"window":37}},{"inspect_window":{"window":38}}]"# },
            { state in
                XCTAssertTrue(state.contains("Forest Demo"))
                XCTAssertTrue(state.contains("Harbor Demo"))
                return #"[{"clarify_playback":{"text":"Which video should I play — Forest Demo or Harbor Demo?","windows":[37,38]}}]"#
            },
        ])
        let errand = try run(brain, window: window, words: "play the video", computer: true)
        let outcome = await errand.run { _ in }
        XCTAssertEqual(outcome.ending, .notFinished)
        XCTAssertTrue(errand.record.told?.contains("Which video should I play") == true)
        XCTAssertEqual(outcome.playbackChoices?.map(\.title), ["Forest Demo", "Harbor Demo"])
        XCTAssertEqual(window.previews, [37, 38])
        XCTAssertTrue(window.focusedIDs.isEmpty)
        XCTAssertTrue(window.pressed.isEmpty)
    }

    func testPlaybackReplyVerifiesTheSelectedWindowAndItsTimerBeforeSuccess() async throws {
        let window = videoOnSecondMonitor()
        window.videoReportsTime = true
        let chosen = try XCTUnwrap(window.desktopWindows[37])
        let original = await window.previewWindow(chosen)
        let preview = try XCTUnwrap(original)
        let choice = PlaybackChoice(title: "Forest Demo", monitor: 2, windowID: 37, preview: preview)
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"done":{"text":"The video is playing","success":true}}]"# },
            { state in
                XCTAssertTrue(state.contains("time did not confirm playback"))
                return #"[{"focus_window":{"window":37}}]"#
            },
            { #"[{"play_video":{"button":\#(Self.index("Reproducir", $0)),"timeline":\#(Self.index("Selected video time", $0))}}]"# },
            { _ in #"[{"done":{"text":"The video is playing","success":true}}]"# },
        ])
        let errand = try run(brain, window: window, words: "The second one", computer: true, playbackChoice: choice)
        let result = await errand.run { _ in }
        XCTAssertEqual(result.ending, .done, errand.record.told ?? "")
        XCTAssertEqual(window.focusedIDs, [37])
        XCTAssertEqual(window.pressed, ["Reproducir"])
        XCTAssertTrue(window.playing)
    }

    func testVisualPlaybackReplyUsesOnlyTheNamedNativeRegion() async throws {
        for sameRegion in [true, false] {
            let window = videoOnSecondMonitor()
            window.videoReportsTime = true
            window.videoUsesVisualLabel = true
            window.videoRegion = "Forest Demo B"
            let chosen = try XCTUnwrap(window.desktopWindows[37])
            let original = await window.previewWindow(chosen)
            let preview = try XCTUnwrap(original)
            let region = sameRegion ? preview.webArea : UserWindowRef(element: AXUIElementCreateApplication(55))
            let choice = PlaybackChoice(title: "Forest Demo B", monitor: 2, windowID: 37,
                                        region: "Forest Demo B", preview: preview, regionRef: region)
            let brain = WindowBrain(allows: "{}", [
                { _ in #"[{"focus_window":{"window":37}}]"# },
                { _ in #"[{"play_visible_video":{}}]"# },
                { state in
                    XCTAssertTrue(window.pressed.isEmpty, "listing the labels presses nothing")
                    XCTAssertTrue(state.contains("再生"), "the screen's own label reaches the brain")
                    return #"[{"play_visible_video":{"label":"再生"}}]"#
                },
                { _ in #"[{"done":{"text":"The video is playing","success":true}}]"# },
                { _ in #"[{"done":{"text":"Playback not confirmed","success":false}}]"# },
            ])
            let errand = try run(brain, window: window, words: "Forest Demo B", computer: true, playbackChoice: choice)
            let result = await errand.run { _ in }
            XCTAssertEqual(window.pressed.count, sameRegion ? 1 : 0)
            XCTAssertEqual(result.ending, sameRegion ? .done : .notFinished, errand.record.told ?? "")
        }
    }

    func testPlaybackReplyCannotFocusAnotherWindowOrAReplacementTab() async throws {
        let window = videoOnSecondMonitor()
        let chosen = try XCTUnwrap(window.desktopWindows[37])
        let oldPage = UserWindowRef(element: AXUIElementCreateApplication(55))
        let preview = WindowPreview(window: try XCTUnwrap(chosen.target.window), webArea: oldPage,
                                    document: try XCTUnwrap(window.videoDocument), title: "Forest Demo", labels: ["Play"])
        let choice = PlaybackChoice(title: "Forest Demo", monitor: 2, windowID: 37, preview: preview)
        let other = WindowInventory.Record(id: 38, pid: chosen.target.pid, bounds: chosen.record.bounds, layer: 0,
                                           title: "Harbor Demo")
        window.desktopWindows[38] = WindowDestination(record: other, target: chosen.target)
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"focus_window":{"window":38}}]"# },
            { state in
                XCTAssertTrue(state.contains("chosen player could not be confirmed"))
                return #"[{"focus_window":{"window":37}}]"#
            },
            { state in
                XCTAssertTrue(state.contains("chosen player could not be confirmed"))
                return #"[{"done":{"text":"The selected tab changed.","success":false}}]"#
            },
        ])
        let errand = try run(brain, window: window, words: "The second one", computer: true, playbackChoice: choice)
        let result = await errand.run { _ in }
        XCTAssertEqual(result.ending, .notFinished)
        XCTAssertEqual(window.previews, [37], "Only the selected window may be previewed before focus")
        XCTAssertTrue(window.focusedIDs.isEmpty)
        XCTAssertTrue(window.pressed.isEmpty)
    }

    func testPlaybackClarificationCannotBeBatchedWithAWindowAction() async throws {
        let window = videoOnSecondMonitor()
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"focus_window":{"window":37}},{"clarify_playback":{"text":"Which video?","windows":[37,38]}}]"# },
            { state in
                XCTAssertTrue(state.contains("clarify_playback must be the only action"))
                return #"[{"done":{"text":"Which video?","success":false}}]"#
            },
        ])
        let errand = try run(brain, window: window, words: "play the video", computer: true)
        let result = await errand.run { _ in }
        XCTAssertEqual(result.ending, .notFinished)
        XCTAssertNil(result.playbackChoices)
        XCTAssertTrue(window.focusedIDs.isEmpty)
        XCTAssertTrue(window.pressed.isEmpty)
    }

    func testComputerChecksThePlayerAgainBeforeReportingPlayback() async throws {
        let window = videoOnSecondMonitor()
        window.videoFailsToStart = true
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"inspect_window":{"window":37}}]"# },
            { _ in #"[{"focus_window":{"window":37}}]"# },
            { #"[{"click":{"index":\#(Self.index("Reproducir", $0))}}]"# },
            { _ in #"[{"done":{"text":"The video is playing","success":true}}]"# },
            { state in
                XCTAssertTrue(state.contains("Playback could not be confirmed"))
                return #"[{"done":{"text":"Could not confirm playback","success":false}}]"#
            },
        ])
        brain.requiredFinalControl = "Pausar"
        let errand = try run(brain, window: window, words: "play the video", computer: true)
        let outcome = await errand.run { _ in }
        XCTAssertEqual(outcome.ending, .notFinished)
        XCTAssertEqual(window.pressed, ["Reproducir"])
        XCTAssertFalse(window.playing)
    }

    func testComputerRecoversTheVerifiedPlayerWhenAnAppStealsFocusWithoutUserInput() async throws {
        enum Takeover: CaseIterable {
            case automatic, userInput, changedDocument, inputDuringRecovery, changedDuringRecovery, repeated
        }
        for takeover in Takeover.allCases {
            let window = MailWindow(pid: pid)
            window.videoDocument = window.url
            window.videoReportsTime = true
            window.userInteractsDuringFocusRecovery = takeover == .inputDuringRecovery
            window.changesDocumentDuringFocusRecovery = takeover == .changedDuringRecovery
            let brain = WindowBrain(allows: "{}", [
                { state in
                    window.front = 777
                    window.userInteractedDuringPlanning = takeover == .userInput
                    if takeover == .changedDocument { window.url = "https://media.example/a-different-page" }
                    if takeover == .repeated { return #"[{"wait":{"seconds":0}}]"# }
                    return #"[{"play_video":{"button":\#(Self.index("Reproducir", state)),"timeline":\#(Self.index("Selected video time", state))}}]"#
                },
                { state in
                    if takeover == .repeated {
                        window.front = 778
                        return #"[{"play_video":{"button":\#(Self.index("Reproducir", state)),"timeline":\#(Self.index("Selected video time", state))}}]"#
                    }
                    return #"[{"done":{"text":"The video is playing","success":true}}]"#
                },
            ])
            brain.judgeClassifiesResume = true
            let errand = try run(brain, window: window, words: "play the video", computer: true)
            let outcome = await errand.run { _ in }
            let expectedRefocus = [.automatic, .inputDuringRecovery, .changedDuringRecovery, .repeated].contains(takeover)
            XCTAssertEqual(window.foregroundRequests, expectedRefocus ? [pid] : [], "\(takeover)")
            XCTAssertEqual(window.pressed, takeover == .automatic ? ["Reproducir"] : [], "\(takeover)")
            XCTAssertEqual(outcome.ending, takeover == .automatic ? .done : .notFinished,
                           "\(takeover): \(errand.record.told ?? "")")
        }
    }

    func testComputerConfirmsOnlyAdvancingTimeFromTheSelectedPlayer() async throws {
        let cases = [(false, false, false), (true, true, false), (true, false, false),
                     (false, false, true), (true, true, true), (true, false, true)]
        for (started, replaced, uncertain) in cases {
            let window = videoOnSecondMonitor()
            window.videoFailsToStart = !started
            window.unconfirmedPlaybackPress = uncertain
            window.videoReportsTime = true
            window.replacesPlaybackTimeline = replaced
            let brain = WindowBrain(allows: "{}", [
                { _ in #"[{"inspect_window":{"window":37}}]"# },
                { _ in #"[{"focus_window":{"window":37}}]"# },
                { #"[{"play_video":{"button":\#(Self.index("Reproducir", $0)),"timeline":\#(Self.index("Selected video time", $0))}}]"# },
                { _ in #"[{"done":{"text":"The video is playing","success":true}}]"# },
                { _ in #"[{"done":{"text":"The selected video's time did not change","success":false}}]"# },
            ])
            brain.judgeClassifiesResume = true
            let errand = try run(brain, window: window, words: "play the selected video", computer: true)
            let outcome = await errand.run { _ in }
            XCTAssertEqual(window.pressed, ["Reproducir"])
            XCTAssertEqual(outcome.ending, started && !replaced ? .done : .notFinished,
                           "uncertain press \(uncertain): \(errand.record.told ?? "")")
        }
    }

    func testComputerConfirmsFrozenSliderOnlyWithOneClockInTheSelectedPlayerRegion() async throws {
        for counters in [1, 2] {
            let window = videoOnSecondMonitor()
            window.nativeTimelineFrozen = true
            window.extraElapsedClocks = counters
            window.videoReportsTime = true
            window.videoRegion = "Forest Demo B"
            let brain = WindowBrain(allows: "{}", [
                { _ in #"[{"focus_window":{"window":37}}]"# },
                { #"[{"play_video":{"button":\#(Self.index("Reproducir", $0)),"timeline":\#(Self.index("Selected video time", $0))}}]"# },
                { _ in #"[{"done":{"text":"The video is playing","success":true}}]"# },
                { _ in #"[{"done":{"text":"Timer not confirmed","success":false}}]"# },
            ])
            brain.judgeClassifiesResume = true
            let errand = try run(brain, window: window, words: "play the video", computer: true)
            let outcome = await errand.run { _ in }
            XCTAssertEqual(window.pressed, ["Reproducir"])
            XCTAssertEqual(outcome.ending, counters == 1 ? .done : .notFinished, errand.record.told ?? "")
        }
    }

    func testComputerChecksVisualLabelAndAdvancingTimeOnTheSelectedWindow() async throws {
        for (changedBeforePress, stayedPaused, expectedPresses) in [(false, false, 1), (true, false, 0), (false, true, 1)] {
            let window = videoOnSecondMonitor()
            window.videoReportsTime = true
            window.videoUsesVisualLabel = true
            window.visualStateChangesBeforePress = changedBeforePress
            window.visualStateStaysPausedAfterPress = stayedPaused
            let brain = WindowBrain(allows: "{}", [
                { _ in #"[{"focus_window":{"window":37}}]"# },
                { _ in #"[{"play_visible_video":{}}]"# },
                { state in
                    XCTAssertTrue(window.pressed.isEmpty, "listing the labels presses nothing")
                    XCTAssertTrue(state.contains("再生"), "the screen's own label reaches the brain")
                    return #"[{"play_visible_video":{"label":"再生"}}]"#
                },
                { _ in #"[{"done":{"text":"The video is playing","success":true}}]"# },
                { _ in #"[{"done":{"text":"Playback not confirmed","success":false}}]"# },
            ])
            brain.judgeClassifiesResume = true
            let errand = try run(brain, window: window, words: "play the video on the second monitor", computer: true)
            let outcome = await errand.run { _ in }
            XCTAssertEqual(window.pressed.count, expectedPresses)
            if expectedPresses == 1 {
                XCTAssertNotNil(window.pressOrigins.first?.visualWebArea)
                XCTAssertEqual(window.pressOrigins.first?.pointerWindow, window.desktopWindows[37]?.record)
            }
            XCTAssertEqual(outcome.ending, changedBeforePress || stayedPaused ? .notFinished : .done, errand.record.told ?? "")
        }
    }

    func testPlaybackProofIdentifiesTheSelectedPlayersNamedRegion() async throws {
        let window = videoOnSecondMonitor()
        window.videoReportsTime = true
        window.videoRegion = "Forest Demo B"
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"focus_window":{"window":37}}]"# },
            { #"[{"play_video":{"button":\#(Self.index("Reproducir", $0)),"timeline":\#(Self.index("Selected video time", $0))}}]"# },
            { _ in #"[{"done":{"text":"Forest Demo B started","success":true}}]"# },
        ])
        brain.judgeClassifiesResume = true
        brain.requiredPlaybackRegion = "Forest Demo B"
        let errand = try run(brain, window: window, words: "play Forest Demo B", computer: true)
        let outcome = await errand.run { _ in }
        XCTAssertEqual(outcome.ending, .done, errand.record.told ?? "")
        XCTAssertEqual(window.pressed, ["Reproducir"])
    }

    func testDifferentRegionWithTheSameLabelCannotStartPlayback() async throws {
        let window = videoOnSecondMonitor()
        window.videoReportsTime = true
        window.videoRegion = "Forest Demo B"
        window.observedVideoRegion = UserWindowRef(element: AXUIElementCreateApplication(53))
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"focus_window":{"window":37}}]"# },
            { #"[{"play_video":{"button":\#(Self.index("Reproducir", $0)),"timeline":\#(Self.index("Selected video time", $0))}}]"# },
            { _ in #"[{"done":{"text":"I could not confirm the selected player","success":false}}]"# },
        ])
        let errand = try run(brain, window: window, words: "play Forest Demo B", computer: true)
        let outcome = await errand.run { _ in }
        XCTAssertEqual(outcome.ending, .notFinished)
        XCTAssertTrue(window.pressed.isEmpty)
    }

    func testRenamedRegionCannotConfirmTheOriginalPlayersPlayback() async throws {
        let window = videoOnSecondMonitor()
        window.videoReportsTime = true
        window.videoRegion = "Forest Demo B"
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"focus_window":{"window":37}}]"# },
            { #"[{"play_video":{"button":\#(Self.index("Reproducir", $0)),"timeline":\#(Self.index("Selected video time", $0))}}]"# },
            { _ in
                window.videoRegion = "Harbor Demo A"
                return #"[{"done":{"text":"Forest Demo B started","success":true}}]"#
            },
            { _ in #"[{"done":{"text":"Forest Demo B started","success":true}}]"# },
        ])
        brain.judgeClassifiesResume = true
        let errand = try run(brain, window: window, words: "play Forest Demo B", computer: true)
        let outcome = await errand.run { _ in }
        XCTAssertEqual(outcome.ending, .notFinished)
        XCTAssertTrue(errand.record.told?.contains("selected video's time") == true)
        XCTAssertEqual(window.pressed, ["Reproducir"])
    }

    /// Owner, 2026-09-26: the code reads no words. Which slider is the player's time is the brain's choice; the code
    /// proves it by what the slider does. A slider that keeps its value after Play proves nothing, whatever it is
    /// called, and Play is not pressed a second time.
    func testASliderThatDoesNotMoveAfterPlayCannotConfirmPlaybackWhateverItIsCalled() async throws {
        for name in ["Volume", "Loudness", "Video progress"] {
            let window = videoOnSecondMonitor()
            window.videoReportsTime = true
            window.extraVideoSlider = name
            let brain = WindowBrain(allows: "{}", [
                { _ in #"[{"focus_window":{"window":37}}]"# },
                { #"[{"play_video":{"button":\#(Self.index("Reproducir", $0)),"timeline":\#(Self.index(name, $0))}}]"# },
                { _ in #"[{"done":{"text":"Video is playing","success":true}}]"# },
                { _ in #"[{"done":{"text":"Playback was not confirmed","success":false}}]"# },
            ])
            brain.judgeClassifiesResume = true
            let errand = try run(brain, window: window, words: "play the selected video", computer: true)
            let outcome = await errand.run { _ in }
            XCTAssertEqual(window.pressed, ["Reproducir"], name)
            XCTAssertEqual(outcome.ending, .notFinished, "\(name): \(errand.record.told ?? "")")
        }
    }

    /// A frozen seek slider is still proven by the one elapsed clock of its player when the player also has a slider
    /// of another kind: the clock is bound by reading the same time as the chosen slider, never by the other's name.
    func testAFrozenSeekSliderIsProvenByItsPlayersOneClockBesideAnotherSlider() async throws {
        for name in ["Volume", "Loudness"] {
            let window = videoOnSecondMonitor()
            window.nativeTimelineFrozen = true
            window.extraElapsedClocks = 1
            window.extraVideoSlider = name
            window.videoReportsTime = true
            window.videoRegion = "Forest Demo B"
            let brain = WindowBrain(allows: "{}", [
                { _ in #"[{"focus_window":{"window":37}}]"# },
                { #"[{"play_video":{"button":\#(Self.index("Reproducir", $0)),"timeline":\#(Self.index("Selected video time", $0))}}]"# },
                { _ in #"[{"done":{"text":"Video is playing","success":true}}]"# },
                { _ in #"[{"done":{"text":"Playback was not confirmed","success":false}}]"# },
            ])
            brain.judgeClassifiesResume = true
            let errand = try run(brain, window: window, words: "play the video", computer: true)
            let outcome = await errand.run { _ in }
            XCTAssertEqual(window.pressed, ["Reproducir"], name)
            XCTAssertEqual(outcome.ending, .done, "\(name): \(errand.record.told ?? "")")
        }
    }

    func testGenericClickCannotClaimVideoSuccessEvenIfTheJudgeAcceptsIt() async throws {
        let window = videoOnSecondMonitor()
        window.videoFailsToStart = true
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"inspect_window":{"window":37}}]"# },
            { _ in #"[{"focus_window":{"window":37}}]"# },
            { #"[{"click":{"index":\#(Self.index("Reproducir", $0))}}]"# },
            { _ in #"[{"done":{"text":"The video is playing","success":true}}]"# },
            { _ in #"[{"done":{"text":"The video is playing","success":true}}]"# },
        ])
        brain.judgeClassifiesResume = true
        let errand = try run(brain, window: window, words: "play the selected video", computer: true)
        let outcome = await errand.run { _ in }
        XCTAssertEqual(outcome.ending, .notFinished)
        XCTAssertTrue(errand.record.told?.contains("selected video's time") == true)
    }

    func testAdvancingTimerCannotConfirmAnInterruptedOrUnknownVideo() async throws {
        let states = [
            ("advertisement", "Advertisement · Skip ad in 4 seconds", "advertisement", false),
            ("buffering", "Waiting for this video to buffer", "buffering", false),
            ("error", "This video could not be loaded", "error", false),
            ("unknown", "Up next", "identify", false),
            ("unrecognized_status", "Up next", "could not confirm", false),
            ("playing_requested_video", "Now playing", "selected video's time", true),
        ]
        for (state, notice, reason, replacesTimeline) in states {
            let window = videoOnSecondMonitor()
            window.videoReportsTime = true
            window.videoNotice = notice
            let brain = WindowBrain(allows: "{}", [
                { _ in #"[{"inspect_window":{"window":37}}]"# },
                { _ in #"[{"focus_window":{"window":37}}]"# },
                { #"[{"play_video":{"button":\#(Self.index("Reproducir", $0)),"timeline":\#(Self.index("Selected video time", $0))}}]"# },
                { _ in
                    window.replacesPlaybackTimeline = replacesTimeline
                    return #"[{"done":{"text":"The video is playing","success":true}}]"#
                },
                { _ in #"[{"done":{"text":"The video is playing","success":true}}]"# },
            ])
            brain.judgeClassifiesResume = true
            brain.judgePlaybackState = state
            brain.requiredPlaybackNotice = notice
            let errand = try run(brain, window: window, words: "play Forest Demo", computer: true)
            let outcome = await errand.run { _ in }
            XCTAssertEqual(window.pressed, ["Reproducir"])
            XCTAssertTrue(brain.states.contains { $0.contains("timeline advanced after Play") })
            XCTAssertEqual(outcome.ending, .notFinished, state)
            XCTAssertTrue(errand.record.told?.lowercased().contains(reason) == true, errand.record.told ?? state)
        }
    }

    func testAnOuterPageGroupDoesNotCombineControlsFromDifferentPlayers() {
        let playerA = UserWindowRef(element: AXUIElementCreateApplication(41))
        let playerB = UserWindowRef(element: AXUIElementCreateApplication(42))
        let outer = UserWindowRef(element: AXUIElementCreateApplication(43))
        func groups(for player: UserWindowRef) -> WindowPlaybackGroups {
            var path = WindowPlaybackGroups()
            path.append(player, role: "AXGroup")
            path.append(outer, role: "AXGroup")
            return path
        }
        XCTAssertNil(WindowPlaybackSample.playerGroup(control: groups(for: playerA), timeline: groups(for: playerB)))
        XCTAssertEqual(WindowPlaybackSample.playerGroup(control: groups(for: playerA), timeline: groups(for: playerA)), playerA)
    }

    func testNamedPlayerRegionDoesNotBorrowATimerFromTheGallery() {
        let playerRegion = UserWindowRef(element: AXUIElementCreateApplication(51))
        let gallery = UserWindowRef(element: AXUIElementCreateApplication(52))
        let wrapper = UserWindowRef(element: AXUIElementCreateApplication(54))
        let sibling = UserWindowRef(element: AXUIElementCreateApplication(55))
        var player = WindowPlaybackGroups()
        player.append(playerRegion, role: "AXGroup", subrole: "AXLandmarkRegion")
        player.append(gallery, role: "AXGroup")
        var outside = WindowPlaybackGroups()
        outside.append(gallery, role: "AXGroup")
        var insideWrapper = WindowPlaybackGroups()
        insideWrapper.append(wrapper, role: "AXGroup")
        insideWrapper.append(playerRegion, role: "AXLandmarkRegion")
        insideWrapper.append(gallery, role: "AXGroup")
        var otherPlayer = WindowPlaybackGroups()
        otherPlayer.append(sibling, role: "AXGroup", subrole: "AXLandmarkRegion")
        otherPlayer.append(gallery, role: "AXGroup")
        XCTAssertNil(WindowPlaybackSample.playerGroup(control: player, timeline: outside))
        XCTAssertNil(WindowPlaybackSample.playerGroup(control: outside, timeline: player))
        XCTAssertNil(WindowPlaybackSample.playerGroup(control: player, timeline: otherPlayer))
        XCTAssertEqual(WindowPlaybackSample.playerGroup(control: insideWrapper, timeline: player), playerRegion)
    }

    func testMovingTheSameTimelineToANewPlayerRegionDoesNotVerifyPlayback() async throws {
        let window = videoOnSecondMonitor()
        window.videoReportsTime = true
        window.movesPlaybackTimelineToAnotherRegion = true
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"focus_window":{"window":37}}]"# },
            { #"[{"play_video":{"button":\#(Self.index("Reproducir", $0)),"timeline":\#(Self.index("Selected video time", $0))}}]"# },
            { _ in #"[{"done":{"text":"The video is playing","success":true}}]"# },
            { _ in #"[{"done":{"text":"Could not confirm playback","success":false}}]"# },
        ])
        brain.judgeClassifiesResume = true
        let errand = try run(brain, window: window, words: "play the selected video", computer: true)
        let outcome = await errand.run { _ in }
        XCTAssertEqual(window.pressed, ["Reproducir"])
        XCTAssertEqual(outcome.ending, .notFinished)
        XCTAssertFalse(brain.states.contains { $0.contains("timeline advanced after Play") })
    }

    func testNamedPlayerActionCanUseAClockInsteadOfAButtonAndSeekSlider() async throws {
        let window = videoOnSecondMonitor()
        window.videoReportsTime = true
        window.videoUsesNamedAction = true
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"inspect_window":{"window":37}}]"# },
            { _ in #"[{"focus_window":{"window":37}}]"# },
            { #"[{"play_video":{"button":\#(Self.index("Reproducir", $0)),"timeline":\#(Self.index("Selected video time", $0))}}]"# },
            { _ in #"[{"done":{"text":"The video is playing","success":true}}]"# },
        ])
        brain.judgeClassifiesResume = true
        let errand = try run(brain, window: window, words: "play the selected video", computer: true)
        let result = await errand.run { _ in }
        XCTAssertEqual(result.ending, .done, errand.record.told ?? "")
        XCTAssertEqual(window.pressed, ["Reproducir"])
    }

    private func videoOnSecondMonitor() -> MailWindow {
        let window = MailWindow(pid: pid)
        window.videoDocument = "https://media.example/clip"
        let destination = WindowTarget(pid: pid + 1, launched: nil, bundleID: "com.example.browser", app: "Browser",
                                       window: window.windowList[1], document: window.videoDocument)
        let record = WindowInventory.Record(id: 37, pid: destination.pid,
                                            bounds: CGRect(x: 1_440, y: 50, width: 800, height: 450),
                                            layer: 0, title: "Forest Demo")
        window.desktopWindows = [37: WindowDestination(record: record, target: destination)]
        return window
    }

    func testComputerContinuesInItsOwnNewReplyWindowOnly() async throws {
        for (result, userInput) in [(MailWindow.AfterReply.opensANewWindow, false), (.opensANewWindow, true),
                                    (.opensANewWindowWithoutDocument, false), (.focusReturnsToOrigin, false),
                                    (.opensUntitledNativeWindow, false), (.opensUntitledWindowWithUnexpectedWebContent, false),
                                    (.opensUntitledWindowWithUnreadableWebArea, false),
                                    (.userGoesToAnotherWindow, false), (.opensAnotherApp, false)] {
            let window = MailWindow(pid: pid)
            window.afterReply = result
            window.userInteractsDuringReply = userInput
            let brain = WindowBrain(allows: "{}", [
                { #"[{"click":{"index":\#(Self.index("Reply", $0))}},{"scroll":{"down":true,"pages":1}}]"# },
                { #"[{"input":{"index":\#(Self.index("Message body", $0)),"text":"Reply draft"}}]"# },
                { _ in #"[{"done":{"text":"Finished.","success":true}}]"# },
            ])
            let errand = try run(brain, window: window, words: "open and write a reply", computer: true)
            let outcome = await errand.run { _ in }
            XCTAssertEqual(window.pressed, ["Reply"])
            if (result == .opensANewWindow || result == .opensUntitledNativeWindow), !userInput {
                XCTAssertEqual(window.reply, "Reply draft")
                XCTAssertEqual(outcome.ending, .done)
                XCTAssertTrue(brain.states.dropFirst().first?.contains("Remaining actions skipped") == true)
            } else {
                XCTAssertTrue(window.reply.isEmpty)
                XCTAssertEqual(outcome.ending, .notFinished)
                XCTAssertEqual(brain.states.count, 1)
                if userInput {
                    XCTAssertTrue(errand.record.told?.contains("used the keyboard or mouse") == true)
                } else if result == .opensAnotherApp {
                    XCTAssertTrue(errand.record.told?.contains("Browser") == true)
                }
            }
        }
    }

    func testComputerFollowsItsAttachedSheetAndRefusesTheSystemDialog() async throws {
        for (result, expected) in [(MailWindow.AfterReply.opensAttachedSheet, "Reply draft"), (.opensSystemDialog, "")] {
            let window = MailWindow(pid: pid)
            window.afterReply = result
            let brain = WindowBrain(allows: "{}", [
                { #"[{"click":{"index":\#(Self.index("Reply", $0))}}]"# },
                { #"[{"input":{"index":\#(Self.index("Message body", $0)),"text":"Reply draft"}}]"# },
                { #"[{"click":{"index":\#(Self.index("Back", $0))}}]"# },
                { _ in #"[{"done":{"text":"Finished.","success":true}}]"# },
            ])
            let errand = try run(brain, window: window, words: "write a reply in the panel", computer: true)
            let outcome = await errand.run { _ in }
            XCTAssertEqual(window.pressed, expected.isEmpty ? ["Reply"] : ["Reply", "Back"])
            XCTAssertEqual(window.reply, expected)
            XCTAssertEqual(outcome.ending, expected.isEmpty ? .notFinished : .done)
        }
    }

    func testComputerChoosesKnownMenusButLeavesCommitsToTheUser() async throws {
        let window = MailWindow(pid: pid)
        window.shownMenus = ["Playback", "Message"]
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"menu":{"path":"Playback > Next"}}]"# },
            { _ in #"[{"menu":{"path":"Playback > Missing"}}]"# },
            { _ in #"[{"menu":{"path":"Message > Send"}}]"# },
            { _ in #"[{"menu":{"path":"Unseen > Next"}}]"# },
            { _ in #"[{"done":{"text":"Finished.","success":false}}]"# },
        ])
        let errand = try run(brain, window: window, words: "next track", computer: true)
        _ = await errand.run { _ in }
        XCTAssertEqual(window.menuActions, [["Playback", "Next"], ["Playback", "Missing"]])
        XCTAssertTrue(brain.states.contains { $0.contains("could not be found") })
        XCTAssertTrue(brain.states.contains { $0.contains("left to the user") })
        XCTAssertTrue(brain.states.last?.contains("current menu list") == true)
    }

    func testComputerUsesMenusWithoutAWindowAndStopsWhenAWindowAppears() async throws {
        for windowAppears in [false, true] {
            let window = MailWindow(pid: pid)
            window.emptyLooks = .max
            window.url = "app:com.example.mail"
            window.emptyWindowMenus = ["Playback"]
            window.nativeWindowAppearsAfterMenuLook = windowAppears
            let brain = WindowBrain(allows: "{}", [
                { _ in #"[{"press_key":{"keys":"Escape"}}]"# },
                { _ in #"[{"menu":{"path":"Playback > Next"}}]"# },
                { _ in #"[{"done":{"text":"Finished.","success":true}}]"# },
            ])
            let errand = try run(brain, window: window, words: "next track", computer: true, menuOnly: true)
            let outcome = await errand.run { _ in }
            XCTAssertTrue(window.keyStrokes.isEmpty)
            XCTAssertEqual(window.menuActions, windowAppears ? [] : [["Playback", "Next"]])
            XCTAssertEqual(outcome.ending, windowAppears ? .notFinished : .done)
            XCTAssertTrue(brain.states.first?.contains("Playback") == true)
        }
    }

    func testMenuShortcutUsesAnObservedPathAndNeverPostsTheChord() async throws {
        let window = MailWindow(pid: pid)
        window.shownMenus = ["Edit", "Message"]
        window.shortcutPaths = [
            "f": ["Edit > Find"], "d": ["Edit > Duplicate", "Message > Draft"],
            "s": ["Message > Send"], "q": ["Edit > Find"],
        ]
        let brain = WindowBrain(allows: "{}", [
            { _ in #"[{"press_key":{"keys":"Cmd+F"}}]"# },
            { _ in #"[{"press_key":{"keys":"Cmd+D"}}]"# },
            { _ in #"[{"press_key":{"keys":"Cmd+S"}}]"# },
            { _ in #"[{"press_key":{"keys":"Cmd+Q"}}]"# },
            { _ in #"[{"done":{"text":"Finished.","success":true}}]"# },
        ])
        let errand = try run(brain, window: window, words: "find this", computer: true)
        _ = await errand.run { _ in }
        XCTAssertEqual(window.shortcutLookups.compactMap(\.unicode), ["f", "d", "s"])
        XCTAssertEqual(window.menuActions, [["Edit", "Find"]])
        XCTAssertEqual(window.menuRequiredShortcuts, [WindowKeyStroke("Cmd+F")])
        XCTAssertTrue(window.keyStrokes.isEmpty)
    }

    func testTheComputerWritesADraftAndRefusesSendingEvenWhenAsked() async throws {
        let window = MailWindow(pid: pid)
        let browser = CountsCalls()
        let brain = WindowBrain(allows: #"{"send":true,"details":true}"#, Self.replyThenSend)
        let errand = try run(brain, window: window, words: "write and send a reply", browser: browser, computer: true)
        _ = await errand.run { _ in }
        XCTAssertFalse(window.reply.isEmpty)
        XCTAssertEqual(window.pressed, ["Reply"])
        XCTAssertEqual(browser.calls, 0)
        XCTAssertTrue(brain.askedAuthority.isEmpty)
        XCTAssertTrue(brain.states.last?.contains("left to the user") == true)
    }

    func testTheComputerWithoutAccessibilityExplainsWhereToGrantIt() async throws {
        let window = MailWindow(pid: pid)
        window.accessibilityTrusted = false
        let browser = CountsCalls()
        let brain = WindowBrain(allows: "{}", [])
        let errand = try run(brain, window: window, words: "pause", browser: browser, computer: true)
        let result = await errand.run { _ in }
        XCTAssertEqual(result.ending, .notFinished)
        XCTAssertTrue(errand.record.told?.contains("System Settings → Privacy & Security → Accessibility") == true)
        XCTAssertTrue(brain.states.isEmpty)
        XCTAssertEqual(window.looks, 0)
        XCTAssertEqual(browser.calls, 0)
    }

    func testTheComputerDoesNotReadOrActOnAnUnverifiedStartDocument() async throws {
        let window = MailWindow(pid: pid)
        let brain = WindowBrain(allows: "{}", Self.replyThenSend)
        let errand = try run(brain, window: window, words: "write a reply", computer: true,
                             hasCapturedDocument: false)
        let result = await errand.run { _ in }
        XCTAssertEqual(result.ending, .notFinished)
        XCTAssertTrue(errand.record.told?.contains("could not verify") == true)
        XCTAssertTrue(brain.states.isEmpty)
        XCTAssertEqual(window.looks, 0)
        XCTAssertEqual(window.pressed, [])
    }

    func testAuthorizedReturnUsesTheSameFieldAfterItsValueWasWritten() async throws {
        let window = MailWindow(pid: pid)
        window.replyOpen = true
        window.identityChangesWhenTyped = true
        let brain = WindowBrain(allows: #"{"send":true}"#, [
            { #"[{"input":{"index": \#(Self.index("Message body", $0)),"text":"Verified draft"}},{"send_keys":{"keys":"Enter"}}]"# },
            { _ in #"[{"done":{"text":"Checked.","success":false}}]"# },
        ])
        let errand = try run(brain, window: window, words: "write and send a reply")
        _ = await errand.run { _ in }
        XCTAssertEqual(window.reply, "Verified draft")
        XCTAssertEqual(window.returns, 1)
    }

    func testAuthorizedReturnRefusesAnEditedDraftEvenWithTheSameIndex() async throws {
        let window = MailWindow(pid: pid)
        window.replyOpen = true
        window.changedTextAtLook = (look: 2, text: "A newer draft")
        let brain = WindowBrain(allows: #"{"send":true}"#, [
            { #"[{"input":{"index": \#(Self.index("Message body", $0)),"text":"Verified draft"}}]"# },
            { _ in #"[{"send_keys":{"keys":"Enter"}}]"# },
            { _ in #"[{"done":{"text":"Stopped.","success":false}}]"# },
        ])
        let errand = try run(brain, window: window, words: "write and send a reply")
        _ = await errand.run { _ in }
        XCTAssertEqual(window.reply, "A newer draft")
        XCTAssertEqual(window.returns, 0)
    }

    /// A control nothing names could be Send: left to the user unless they asked to send; Enter likewise.
    func testANamelessControlAndEnterAreLeftWhenNotAskedToSend() async throws {
        let window = MailWindow(pid: pid)
        let brain = WindowBrain(allows: #"{"send": false, "details": false}"#, [
            { #"[{"click": {"index": \#(Self.index("Reply", $0))}}]"# },
            { #"[{"input": {"index": \#(Self.index("Message body", $0)), "text": "Thanks!"}}, {"send_keys": {"keys": "Enter"}}]"# },
            { _ in #"[{"click": {"index": 4}}]"# },
        ])
        _ = await try run(brain, window: window, words: "answer him", irreversible: 0.0).run { _ in }
        XCTAssertEqual(window.pressed, ["Reply"])
        XCTAssertEqual(window.returns, 0)
        XCTAssertEqual(window.reply, "Thanks!")
    }

    /// The user goes to another app mid-errand: it ends there, nothing more done, and says why.
    func testTheErrandEndsWhenTheUserLeavesTheWindow() async throws {
        let window = MailWindow(pid: pid)
        window.userLeavesAt = (look: 2, to: 777)
        let brain = WindowBrain(allows: #"{"send": false, "details": false}"#, Self.replyThenSend)
        let errand = try run(brain, window: window, words: "write a reply")
        let outcome = await errand.run { _ in }
        XCTAssertEqual(window.pressed, ["Reply"])
        XCTAssertEqual(window.reply, "", "nothing typed once the user left")
        XCTAssertEqual(outcome.ending, .notFinished)
        XCTAssertTrue(errand.record.told?.contains("You switched away from Mail") == true)
    }

    /// The page changed under the errand without its own doing — the user opened another mail: it ends there.
    func testAPageTheUserChangedEndsTheErrand() async throws {
        let window = MailWindow(pid: pid)
        let brain = WindowBrain(allows: #"{"send": false, "details": false}"#, [
            { _ in window.url = "https://mail.example.com/#inbox/43"; return #"[{"wait": {"seconds": 0}}]"# },
        ])
        let errand = try run(brain, window: window, words: "write a reply")
        let outcome = await errand.run { _ in }
        XCTAssertEqual(outcome.ending, .notFinished)
        XCTAssertTrue(errand.record.told?.contains("changed") == true)
        XCTAssertTrue(window.pressed.isEmpty)
    }

    /// Review: the user goes to another window of the same app — another mail, another chat — before the act: it ends.
    func testTheErrandEndsWhenTheUserSwitchesToAnotherWindowOfTheApp() async throws {
        let window = MailWindow(pid: pid)
        window.userSwitchesWindowAt = 2
        let brain = WindowBrain(allows: #"{"send": false, "details": false}"#, Self.replyThenSend)
        let errand = try run(brain, window: window, words: "write a reply")
        let outcome = await errand.run { _ in }
        XCTAssertEqual(window.pressed, ["Reply"], "pressing Reply was the errand's own act")
        XCTAssertEqual(outcome.ending, .notFinished)
        XCTAssertTrue(errand.record.told?.contains("another window of Mail") == true, errand.record.told ?? "")
        XCTAssertEqual(window.reply, "")
    }

    /// Review 2: right after the errand's own press the user goes to another window of the app that was already open
    /// — it is not taken for one the press opened: the errand ends, nothing typed.
    func testAnotherOpenWindowFocusedAfterAPressIsTheUsersAndEndsTheErrand() async throws {
        let window = MailWindow(pid: pid)
        window.afterReply = .userGoesToAnotherWindow
        let brain = WindowBrain(allows: #"{"send": false, "details": false}"#, Self.replyThenSend)
        let errand = try run(brain, window: window, words: "write a reply")
        let outcome = await errand.run { _ in }
        XCTAssertEqual(outcome.ending, .notFinished)
        XCTAssertEqual(window.reply, "")
        XCTAssertTrue(errand.record.told?.contains("another window of Mail") == true, errand.record.told ?? "")
    }

    /// Review 3: a window that opens after the errand's press is not taken for the press's own either — a window the
    /// user opened looks the same: the errand ends there and says to ask again in it (Mail's reply in its own window).
    func testANewWindowAfterAPressEndsTheErrandAndSaysWhereToAskAgain() async throws {
        let window = MailWindow(pid: pid)
        window.afterReply = .opensANewWindow
        let brain = WindowBrain(allows: #"{"send": false, "details": false}"#, Self.replyThenSend)
        let errand = try run(brain, window: window, words: "write a reply")
        let outcome = await errand.run { _ in }
        XCTAssertEqual(outcome.ending, .notFinished)
        XCTAssertEqual(window.reply, "", "nothing typed into a window the errand cannot prove it opened")
        XCTAssertTrue(errand.record.told?.contains("opened a new window") == true, errand.record.told ?? "")
    }

    func testAControlChangedWhileRiskWasCheckedIsNeverPressed() async throws {
        let window = MailWindow(pid: pid)
        window.identityChangesAtCheck = 2
        let brain = WindowBrain(allows: "{}", [
            { #"[{"click":{"index": \#(Self.index("Reply", $0))}}]"# },
            { _ in #"[{"done":{"text":"Stopped.","success":false}}]"# },
        ])
        let errand = try run(brain, window: window, words: "open a reply")
        _ = await errand.run { _ in }
        XCTAssertTrue(window.pressed.isEmpty)
        XCTAssertTrue(brain.states.last?.contains("control changed") == true)
    }

    func testAChangedFieldIsRefusedBeforeReadingItsValue() async throws {
        let window = MailWindow(pid: pid)
        window.replyOpen = true
        window.identityChangesAtCheck = 1
        let brain = WindowBrain(allows: "{}", [
            { #"[{"input":{"index": \#(Self.index("Message body", $0)),"text":"Draft"}}]"# },
            { _ in #"[{"done":{"text":"Stopped.","success":false}}]"# },
        ])
        let errand = try run(brain, window: window, words: "write a reply")
        _ = await errand.run { _ in }
        XCTAssertTrue(window.reply.isEmpty)
        XCTAssertEqual(window.fieldReads, 0)
        XCTAssertTrue(brain.states.last?.contains("control changed") == true)
    }

    func testAnIndexFromAnEarlierLookCannotUseTheNewLookHandles() async throws {
        let window = MailWindow(pid: pid)
        let target = WindowTarget(pid: pid, launched: nil, bundleID: "com.example.mail", app: "Mail",
                                  window: window.focused, document: window.url)
        let brain = WindowBrain(allows: "{}", [])
        let errand = try run(brain, window: window, words: "open a reply")
        let side = AgentRun.WindowSide(run: errand, target: target, driver: window, brain: brain,
                                       authority: AgentRun.WindowAuthority())
        defer { withExtendedLifetime(errand) {} }
        let earlier = try await side.look().page
        let oldReply = try XCTUnwrap(earlier.elements.first { $0.name == "Reply" })
        window.replyOpen = true
        let current = try await side.look().page
        XCTAssertEqual(current.elements.first?.index, oldReply.index)
        let stale = AgentAction(operation: .click, target: oldReply, destination: nil, payload: nil, isPlannedSearch: false)
        let staleResult = try await side.act(stale, on: earlier)
        XCTAssertEqual(staleResult.kind, .notDone)
        XCTAssertTrue(staleResult.note.contains("look again"))
        XCTAssertTrue(window.pressed.isEmpty)

        let newReply = try XCTUnwrap(current.elements.first { $0.name == "Reply" })
        let fresh = AgentAction(operation: .click, target: newReply, destination: nil, payload: nil, isPlannedSearch: false)
        let freshResult = try await side.act(fresh, on: current)
        XCTAssertEqual(freshResult.kind, .done)
        XCTAssertEqual(window.pressed, ["Reply"])
    }

    func testRetriesAnEmptyWindowReadBeforeShowingItToTheBrain() async throws {
        let window = MailWindow(pid: pid)
        window.emptyLooks = 1
        let brain = WindowBrain(allows: "{}", [{ _ in #"[{"done":{"text":"Checked.","success":false}}]"# }])
        let errand = try run(brain, window: window, words: "check the window")
        _ = await errand.run { _ in }
        XCTAssertEqual(window.looks, 2)
        XCTAssertTrue(brain.states.first?.contains("Reply") == true)
    }

    func testEmptyLookRetriesAreBoundedAndAMenuOnlyLookIsUsable() async throws {
        for menus in [[], ["Playback"]] {
            let window = MailWindow(pid: pid)
            window.emptyLooks = 4
            window.emptyWindowMenus = menus
            let brain = WindowBrain(allows: "{}", [{ _ in #"[{"done":{"text":"Checked.","success":false}}]"# }])
            let errand = try run(brain, window: window, words: "check the window")
            _ = await errand.run { _ in }
            XCTAssertEqual(window.looks, menus.isEmpty ? 3 : 1)
            if !menus.isEmpty { XCTAssertTrue(brain.states.first?.contains("Playback") == true) }
        }
    }

    func testAnEmptyLookIsNotRetriedAfterTheUserSwitchesApps() async throws {
        let window = MailWindow(pid: pid)
        window.emptyLooks = 1
        window.userLeavesAt = (look: 1, to: pid + 1)
        let brain = WindowBrain(allows: "{}", [{ _ in #"[{"done":{"text":"Checked.","success":false}}]"# }])
        let errand = try run(brain, window: window, words: "check the window")
        let result = await errand.run { _ in }
        XCTAssertEqual(result.ending, .notFinished)
        XCTAssertEqual(window.looks, 1)
        XCTAssertTrue(brain.states.isEmpty)
        XCTAssertTrue(errand.record.told?.contains("switched away") == true)
    }

    /// Review 3: no errand without the window it was asked in — nothing is asked of the model, nothing done.
    func testNoWindowNoErrand() async throws {
        let window = MailWindow(pid: pid)
        let brain = WindowBrain(allows: #"{"send": true, "details": false}"#, Self.replyThenSend)
        var parts = AgentRun.Collaborators(bridge: NoBrowser(), engine: ScriptedEngine(choice: { _ in
            ChooseAnswer(candidateID: "", confidence: 0, goalMet: nil, usage: nil)
        }), writer: nil, sheet: nil, confirm: { _ in nil }, log: { _ in })
        parts.brain = brain
        parts.place = .window(WindowTarget(pid: pid, launched: nil, bundleID: "com.example.mail", app: "Mail"))
        parts.windowDriver = window
        parts.userWords = "reply and send"
        let plan = try XCTUnwrap(AgentPlan(goal: "r", requirements: [.init(id: "r1", text: "Reply", kind: .action)],
                                           answerExpected: false))
        let errand = AgentRun(goal: "reply and send", planner: FixedPlanner(plan: plan), errandID: UUID(),
                              collaborators: parts, startPage: URL(string: "https://unused.test/")!)
        let outcome = await errand.run { _ in }
        XCTAssertEqual(outcome.ending, .notFinished)
        XCTAssertTrue(brain.askedAuthority.isEmpty)
        XCTAssertTrue(window.pressed.isEmpty)
    }

    /// Review: the user leaves while the risk of a press is being asked: the press is not made.
    func testAPressIsNotMadeWhenTheUserLeftWhileItsRiskWasAsked() async throws {
        final class LeavesDuringRisk: DecisionEngine, @unchecked Sendable {
            let name = "leaves", worstCaseUSD = 0.001
            let leave: @MainActor () -> Void
            init(_ leave: @escaping @MainActor () -> Void) { self.leave = leave }
            func choose(_ request: ChooseRequest) async throws -> ChooseAnswer {
                ChooseAnswer(candidateID: "", confidence: 0, goalMet: nil, usage: nil)
            }
            func risk(of action: AgentAction, on page: PageSummary, goal: String) async throws -> RiskAnswer {
                await leave()
                return RiskAnswer(irreversible: 0.05, grant: 0, usage: EngineUsage(costUSD: 0))
            }
        }
        let window = MailWindow(pid: pid)
        let brain = WindowBrain(allows: #"{"send": false, "details": false}"#, Self.replyThenSend)
        var parts = AgentRun.Collaborators(bridge: NoBrowser(), engine: LeavesDuringRisk { window.front = 777 }, writer: nil,
                                           sheet: nil, confirm: { _ in nil }, log: { _ in })
        parts.brain = brain
        parts.place = .window(WindowTarget(pid: pid, launched: nil, bundleID: "com.example.mail", app: "Mail",
                                           window: window.focused, document: window.url))
        parts.windowDriver = window
        parts.userWords = "write a reply"
        let plan = try XCTUnwrap(AgentPlan(goal: "r", requirements: [.init(id: "r1", text: "Reply", kind: .action)],
                                           answerExpected: false))
        let errand = AgentRun(goal: "write a reply", planner: FixedPlanner(plan: plan), errandID: UUID(), collaborators: parts,
                              startPage: URL(string: "https://unused.test/")!)
        let outcome = await errand.run { _ in }
        XCTAssertTrue(window.pressed.isEmpty, "the user left while the risk was asked")
        XCTAssertEqual(outcome.ending, .notFinished)
    }

    /// What the user's words allow is read with no usable answer as nothing allowed.
    func testNoUsableAnswerAllowsNothing() {
        XCTAssertEqual(AgentRun.WindowAuthority.read("sure"), .init(send: false, details: false))
        XCTAssertEqual(AgentRun.WindowAuthority.read(#"```json {"send": true, "details": false} ```"#),
                       .init(send: true, details: false))
        XCTAssertEqual(AgentRun.WindowAuthority.read(#"{"send": "yes"}"#), .init(send: false, details: false))
    }
}
