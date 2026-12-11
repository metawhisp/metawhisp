import ApplicationServices
import XCTest
@testable import MetaWhisp

/// ITER-084 — the eyes on the window the user is looking at, read off a tree made by hand: what the brain is shown
/// of it as a page, and what never reaches it.
final class WindowEyesTests: XCTestCase {
    private func text(_ words: String) -> WindowNode { WindowNode(role: "AXStaticText", value: words) }

    private func button(_ words: String) -> WindowNode {
        WindowNode(role: "AXButton", description: words, pressable: true)
    }

    private func field(_ name: String, value: String = "", role: String = "AXTextArea") -> WindowNode {
        WindowNode(role: role, description: name, value: value, editable: true)
    }

    private func browser(_ page: [WindowNode], url: String = "https://mail.example.com/#inbox/42") -> WindowNode {
        WindowNode(role: "AXWindow", title: "Inbox", children: [
            WindowNode(role: "AXToolbar", children: [WindowNode(role: "AXTextField", description: "Address and search bar",
                                                                 value: "mail.example.com", editable: true)]),
            WindowNode(role: "AXWebArea", url: url, area: 1_000_000, children: page),
        ])
    }

    func testTheNativeTableViewportLeavesBudgetForTheEditor() throws {
        let rows = Array(0..<1_310)
        let shown = Array(9..<28)
        let children = rows + [-1]
        let retained = try XCTUnwrap(WindowReader.visibleTableChildren(children, rows: rows, visibleRows: shown,
                                                                       roleProbeBudget: rows.count,
                                                                       isRow: { rows.contains($0) }))
        XCTAssertEqual(retained, [.rowBoundary] + shown.map(WindowReader.TableChild.element) + [.rowBoundary, .element(-1)])

        let row = WindowNode(role: "AXRow", children: [text("Title"), text("Excerpt"), text("Date"), text("Folder")])
        let table = WindowNode(role: "AXTable", children: retained.prefix(WindowReader.maxNodes / 5).map { _ in row },
                               hasUnobservedRows: true)
        var panes = [table, text("Current note")]
        if retained.count * 5 + panes.count + 1 < WindowReader.maxNodes {
            var editor = field("", value: "Original text")
            editor.description = nil
            editor.element = AXUIElementCreateApplication(42_431)
            panes.append(editor)
        }

        let observed = WindowEyes.look(window: WindowNode(role: "AXWindow", children: panes), bundleID: "com.example.editor")
        let editor = try XCTUnwrap(observed.page.elements.first(where: { $0.role == "textbox" }))
        XCTAssertEqual(editor.name, "Current note")
        XCTAssertEqual(editor.value, "Original text")
        XCTAssertNotNil(observed.handles[editor.index])
        XCTAssertTrue(observed.page.truncated)
        XCTAssertTrue(observed.page.textCut)
    }

    private var additionalRows: [String] {
        (0..<WindowEyes.maxElements).map { "Offscreen row \($0)" }
    }

    func testVisibleRowsKeepOriginalOrderAndSupplementaryChildren() throws {
        let children = ["Header", "row 1", "row 2", "Column", "row 3", "row 4", "Footer"] + additionalRows
        let rows = ["row 1", "row 2", "row 3", "row 4"] + additionalRows
        let retained = try XCTUnwrap(WindowReader.visibleTableChildren(children, rows: rows, visibleRows: ["row 4", "row 2"],
                                                                       roleProbeBudget: rows.count,
                                                                       isRow: { rows.contains($0) }))
        XCTAssertEqual(retained, [.element("Header"), .rowBoundary, .element("row 2"), .element("Column"),
                                  .rowBoundary, .element("row 4"), .element("Footer")])
    }

    func testUnverifiedOmittedRowCannotHideAPasswordLabel() throws {
        let children = ["Password", "Field", "Visible row"] + additionalRows
        let rows = ["Password", "Visible row"] + additionalRows
        let retained = WindowReader.visibleTableChildren(children, rows: rows, visibleRows: ["Visible row"],
                                                         roleProbeBudget: rows.count, isRow: { $0 != "Password" })
        XCTAssertNil(retained)

        var editor = field("", value: "Private draft")
        editor.description = nil
        editor.element = AXUIElementCreateApplication(42_431)
        let nodes = ["Password": text("Password"), "Field": editor, "Visible row": WindowNode(role: "AXRow")]
        let table = WindowNode(role: "AXTable", children: children.compactMap { nodes[$0] })
        let look = WindowEyes.look(window: WindowNode(role: "AXWindow", children: [table]), bundleID: "com.example.editor")
        let sensitive = try XCTUnwrap(look.page.elements.first(where: { $0.role == "textbox" }))
        XCTAssertTrue(sensitive.touchesSecret)
        XCTAssertNil(sensitive.value)
        XCTAssertNil(look.handles[sensitive.index])
    }

    func testARowBoundaryDoesNotAttachAnUnrelatedPasswordLabelToTheEditor() throws {
        let children = ["Password", "Hidden row", "Field", "Visible row"] + additionalRows
        let rows = ["Hidden row", "Visible row"] + additionalRows
        let retained = try XCTUnwrap(WindowReader.visibleTableChildren(children, rows: rows, visibleRows: ["Visible row"],
                                                                       roleProbeBudget: rows.count,
                                                                       isRow: { rows.contains($0) }))

        var editor = field("", value: "Ordinary draft")
        editor.description = nil
        editor.element = AXUIElementCreateApplication(42_431)
        let nodes = ["Password": text("Password"), "Field": editor, "Visible row": WindowNode(role: "AXRow")]
        let table = WindowNode(role: "AXTable", children: retained.compactMap { child in
            switch child {
            case .element(let key): return nodes[key]
            case .rowBoundary: return WindowNode(role: "AXRow")
            }
        }, hasUnobservedRows: true)
        let look = WindowEyes.look(window: WindowNode(role: "AXWindow", children: [table]), bundleID: "com.example.editor")
        let ordinary = try XCTUnwrap(look.page.elements.first(where: { $0.role == "textbox" }))
        XCTAssertFalse(ordinary.touchesSecret)
        XCTAssertEqual(ordinary.value, "Ordinary draft")
        XCTAssertNotNil(look.handles[ordinary.index])
    }

    func testAFieldOutsideATableUsesItsOwnPrecedingSibling() throws {
        let table = WindowNode(role: "AXTable", children: [WindowNode(role: "AXRow")], hasUnobservedRows: true)
        let label = text("Password")
        var editor = field("", value: "Draft")
        editor.description = nil
        editor.element = AXUIElementCreateApplication(42_431)

        for (beforeEditor, secret) in [([label, table], false), ([table, label], true)] {
            let window = WindowNode(role: "AXWindow", children: beforeEditor + [editor])
            let look = WindowEyes.look(window: window, bundleID: "com.example.editor")
            let observed = try XCTUnwrap(look.page.elements.first(where: { $0.role == "textbox" }))
            XCTAssertEqual(observed.touchesSecret, secret)
            XCTAssertEqual(observed.value, secret ? nil : "Draft")
            XCTAssertEqual(look.handles[observed.index] == nil, secret)
        }
    }

    func testAControlMislistedBeforeOtherHiddenRowsPreventsProjection() {
        let children = ["Button", "Hidden row", "Visible row"] + additionalRows
        let retained = WindowReader.visibleTableChildren(children, rows: children, visibleRows: ["Visible row"],
                                                         roleProbeBudget: children.count, isRow: { $0 != "Button" })
        XCTAssertNil(retained)
    }

    func testSmallAndUnverifiedTablesKeepAllTheirChildren() {
        let small = ["Row 1", "Row 2"]
        let smallProjection = WindowReader.visibleTableChildren(small, rows: small, visibleRows: ["Row 1"], roleProbeBudget: 2) { _ in
            XCTFail("A small table needs no role probes")
            return true
        }
        XCTAssertNil(smallProjection)

        let rows = small + additionalRows
        let children = rows + ["Column"]
        for visible in [[], ["Missing"], ["Row 1", "Row 1"]] {
            XCTAssertNil(WindowReader.visibleTableChildren(children, rows: rows, visibleRows: visible,
                                                           roleProbeBudget: rows.count, isRow: { _ in true }))
        }
    }

    func testProjectionDoesNotStartWithoutEnoughBudgetForRowRoles() {
        let rows = Array(0..<501)
        let visible = rows.filter { $0.isMultiple(of: 2) }
        var probes = 0
        let retained = WindowReader.visibleTableChildren(rows, rows: rows, visibleRows: visible, roleProbeBudget: 4) { _ in
            probes += 1
            return true
        }
        XCTAssertNil(retained)
        XCTAssertEqual(probes, 0)
    }

    /// A browser window is its page only: never the address bar or the toolbar. The page's address is its own.
    func testABrowsersWindowIsItsPage() {
        let look = WindowEyes.look(window: browser([text("Hi Andrew, could you send the deck?"), button("Reply")]),
                                   bundleID: "company.thebrowser.dia")
        XCTAssertEqual(look.page.url, "https://mail.example.com/#inbox/42")
        XCTAssertEqual(look.page.title, "Inbox")
        XCTAssertEqual(look.page.elements.map(\.name), ["Reply"])
        XCTAssertEqual(look.page.elements.map(\.role), ["button"])
        XCTAssertEqual(look.page.text, "Hi Andrew, could you send the deck?")
        XCTAssertTrue(look.handles.isEmpty, "a node made by hand has no live element")
    }

    /// The window's own frame buttons (close, minimize, zoom, full screen) are not offered as controls: closing a
    /// window is the user's act, as Cmd-W is, and is never left to a risk score. Read by subrole, in any language.
    func testTheWindowsOwnFrameButtonsAreNotOffered() {
        let frame = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"].map {
            WindowNode(role: "AXButton", subrole: $0, description: "frame", pressable: true)
        }
        let window = WindowNode(role: "AXWindow", title: "Notes", children: frame + [button("New Note")])
        let look = WindowEyes.look(window: window, bundleID: "com.apple.Notes")
        XCTAssertEqual(look.page.elements.map(\.name), ["New Note"])
    }

    func testPassivePreviewShowsOnlyVisibleEnabledControlLabels() {
        let page = WindowNode(role: "AXWebArea", children: [
            text("Private text"), field("Draft", value: "Private draft"),
            WindowNode(role: "AXGroup", protectedContent: true, children: [button("Secret control")]),
            WindowNode(role: "AXButton", title: "Disabled control", enabled: false),
            button("Offscreen Play"), button("Reproducir"),
        ])
        let labels = WindowEyes.webControlLabels(in: page) { $0.description != "Offscreen Play" }
        XCTAssertEqual(labels, ["Reproducir"])
    }

    func testTwoVisiblePlayersKeepTheirNamedAccessibilityRegionsOnPlayAndTime() throws {
        let harbor = WindowNode(role: "AXLandmarkRegion", title: "Harbor Demo A", children: [
            button("Play"), text("0:00 / 0:20"),
        ])
        let forest = WindowNode(role: "AXGroup", subrole: "AXLandmarkRegion", description: "Forest Demo B", children: [
            WindowNode(role: "AXGroup", title: "Transport", children: [button("Play")]),
            text("0:00 / 0:20"),
            WindowNode(role: "AXLandmarkRegion", children: [button("Unnamed region")]),
            WindowNode(role: "AXLandmarkRegion", title: "Private clip", protectedContent: true, children: [button("Hidden")]),
        ])
        let outside = button("Outside")
        let duplicate = WindowNode(role: "AXGroup", subrole: "AXLandmarkRegion", titleElement: "Forest Demo B", children: [
            button("Play"), text("0:00 / 0:20"),
        ])
        let window = browser([harbor, forest, outside, duplicate])
        let observed = WindowEyes.look(window: window, bundleID: "com.example.browser")
        XCTAssertEqual(observed.page.elements.map(\.name),
                       ["Play", "0:00 / 0:20", "Play", "0:00 / 0:20", "Unnamed region", "Outside", "Play", "0:00 / 0:20"])
        XCTAssertEqual(observed.page.elements.map(\.context),
                       ["Harbor Demo A", "Harbor Demo A", "Forest Demo B", "Forest Demo B", nil, nil,
                        "Forest Demo B", "Forest Demo B"])

        var page = observed.page
        page.windowObservation = WindowObservation(surface: .init(pid: 1, launched: nil, window: nil, app: "Browser"))
        let state = BrainPrompt.elements(of: page, previous: nil)
        XCTAssertTrue(state.contains(#"[1]<button region="Harbor Demo A" />"#))
        XCTAssertTrue(state.contains(#"[3]<button region="Forest Demo B" />"#))
        XCTAssertTrue(state.contains(#"[7]<button region="Forest Demo B" />"#), "Duplicate region labels must not remove a candidate")
        XCTAssertTrue(state.contains("[6]<button />"), "An unrelated control must not inherit a neighboring label")

        let webPage = try XCTUnwrap(WindowEyes.page(in: window))
        XCTAssertEqual(WindowEyes.webControlLabels(in: webPage) { _ in true },
                       ["Play in Harbor Demo A", "Play in Forest Demo B", "Unnamed region", "Outside", "Play in Forest Demo B"])
    }

    func testCustomPlaybackActionAndVisibleClockAreObservedWithoutAStandardButton() throws {
        let window = browser([
            WindowNode(role: "AXGroup", title: "Reproducir episodio", pressable: true,
                       children: [text("0:10 / 5:30")]),
            WindowNode(role: "AXImage", title: "Static poster"),
            text("Episode five"),
            text("Playback: Waiting · 0.70s"),
        ])
        let look = WindowEyes.look(window: window, bundleID: "com.example.browser")
        XCTAssertEqual(look.page.elements.map(\.role), ["action", "timer", "timer"])
        XCTAssertEqual(look.page.elements.map(\.name), ["Reproducir episodio", "0:10 / 5:30", "Playback: Waiting · 0.70s"])
        let page = try XCTUnwrap(WindowEyes.page(in: window))
        XCTAssertEqual(WindowEyes.webControlLabels(in: page) { _ in true }, ["Reproducir episodio"])
        XCTAssertEqual(WindowPlaybackReading.clock("١:٢٤ / ٥:٣٠")?.position, 84)
        XCTAssertEqual(WindowPlaybackReading.clock("1:24 / 5:30")?.bounds, 0...330)
        XCTAssertNil(WindowPlaybackReading.clock("1:90"))
        XCTAssertNil(WindowPlaybackReading.clock("2:30 / 1:12"))
    }

    func testNativeSeekSliderReadsElapsedTextWithoutANumericRange() {
        XCTAssertEqual(WindowPlaybackReading.sliderClock("elapsed time: 0:23")?.position, 23)
        XCTAssertEqual(WindowPlaybackReading.sliderClock("elapsed time: ١:٢٤")?.position, 84)
        XCTAssertNil(WindowPlaybackReading.sliderClock("volume: 80%"))
        XCTAssertNil(WindowPlaybackReading.sliderClock("elapsed time: 0:23 / 0:30"))
        XCTAssertNil(WindowPlaybackReading.sliderClock("elapsed time: 0:90"))
    }

    /// An app that is no browser is its whole window: a chat's messages are its text, its composer a field that
    /// shows what it holds — the user's draft — and its address is the app's.
    func testAnAppsWindowIsItsWholeWindowWithItsDraftShown() {
        let chat = WindowNode(role: "AXWindow", title: "Telegram", children: [
            WindowNode(role: "AXList", children: [WindowNode(role: "AXCell", children: [text("When is the call?")])]),
            field("Write a message...", value: "Tomorrow at"),
            button("Send"),
        ])
        let look = WindowEyes.look(window: chat, bundleID: "ru.keepcoder.Telegram")
        XCTAssertEqual(look.page.url, "app:ru.keepcoder.Telegram")
        XCTAssertEqual(look.page.text, "When is the call?\n[Write a message...] Tomorrow at",
                       "what a field holds is in the window's text too")
        XCTAssertEqual(look.page.elements.map(\.name), ["Write a message...", "Send"])
        XCTAssertEqual(look.page.elements.first?.role, "textbox")
        XCTAssertEqual(look.page.elements.first?.value, "Tomorrow at")
    }

    /// A secret field is listed — the brain may need to say a sign-in is the user's part — but without its value,
    /// marked as one, and the page says a sign-in is there.
    func testASecretFieldIsShownWithoutItsValue() {
        let login = browser([WindowNode(role: "AXTextField", subrole: "AXSecureTextField", description: "Password",
                                        value: "hunter2", editable: true), button("Sign in")])
        let look = WindowEyes.look(window: login, bundleID: "com.google.Chrome")
        let secret = look.page.elements[0]
        XCTAssertNil(secret.value)
        XCTAssertEqual(secret.inputType, "password")
        XCTAssertTrue(secret.touchesSecret)
        XCTAssertTrue(look.page.flags.loginForm)
        XCTAssertFalse(look.fullText.contains("hunter2"))
    }

    func testProtectedAndUnreadableValuesAreNotReportedAsEmptyFields() {
        var protected = field("Protected field", value: "private value")
        protected.protectedContent = true
        let unreadable = WindowNode(role: "AXTextField", title: "Unreadable field", editable: true)
        let empty = field("Empty field")
        let look = WindowEyes.look(window: browser([protected, unreadable, empty]), bundleID: "com.google.Chrome")
        XCTAssertEqual(look.page.elements.map(\.value), [nil, nil, ""])
        XCTAssertEqual(look.page.elements.map(\.touchesSecret), [true, false, false])
        XCTAssertFalse(look.fullText.contains("private value"))
    }

    /// Review: a plain text field named as a one-time code or a card's number is a secret one too — its value never
    /// read, never in the text, nothing typed into it.
    func testAFieldNamedASecretIsOneThoughTheAppDoesNotMarkIt() {
        let page = browser([
            WindowNode(role: "AXTextField", description: "One-time code", value: "482913", editable: true),
            WindowNode(role: "AXTextField", placeholder: "Card number", editable: true),
            WindowNode(role: "AXTextField", description: "Pinned note", value: "keep", editable: true),
            WindowNode(role: "AXTextField", description: "Pin title", value: "Q4 plan", editable: true),
            WindowNode(role: "AXTextField", description: "Input", value: "s3cret", titleElement: "Password",
                       editable: true),
        ])
        let look = WindowEyes.look(window: page, bundleID: "com.google.Chrome")
        XCTAssertEqual(look.page.elements.map(\.touchesSecret), [true, true, false, true, true],
                       "a field titled by a label that names a secret is one; \"PIN\" as a word is one — \"Pin title\" "
                       + "too, a veto taken for safety — \"Pinned\" is not")
        XCTAssertFalse(look.fullText.contains("s3cret"))
        XCTAssertNil(look.page.elements[0].value)
        XCTAssertFalse(look.fullText.contains("482913"))
        XCTAssertEqual(look.page.elements[2].value, "keep", "a word inside another word is no secret word")
    }

    /// A control with no words of its own is named by the words inside it, else the text just before it, else its
    /// placeholder; one nothing names is still listed, nameless — an icon the brain must not guess at.
    func testAControlIsNamedByWhatAPersonReads() {
        let page = browser([
            WindowNode(role: "AXButton", pressable: true, children: [text("Forward")]),
            text("Subject"), WindowNode(role: "AXTextField", value: "", editable: true),
            WindowNode(role: "AXTextArea", value: "", placeholder: "Message", editable: true),
            WindowNode(role: "AXButton", pressable: true),
        ])
        let names = WindowEyes.look(window: page, bundleID: "company.thebrowser.dia").page.elements.map(\.name)
        XCTAssertEqual(names, ["Forward", "Subject", "Message", ""])
    }

    func testAnUnnamedBrowserButtonDoesNotBorrowAdjacentPlaybackText() {
        let player = WindowNode(role: "AXLandmarkRegion", title: "Media player", children: [
            text("0:03 / 2:30"),
            WindowNode(role: "AXButton", pressable: true),
            text("Play"),
            WindowNode(role: "AXButton", pressable: true),
            button("Mute"),
            WindowNode(role: "AXButton", pressable: true, children: [text("Pause")]),
        ])
        let elements = WindowEyes.look(window: browser([player]), bundleID: "com.example.browser").page.elements
        XCTAssertEqual(elements.map(\.role), ["timer", "button", "button", "button", "button"])
        XCTAssertEqual(elements.map(\.name), ["0:03 / 2:30", "", "", "Mute", "Pause"])
        XCTAssertTrue(elements.allSatisfy { $0.context == "Media player" })
    }

    /// Every slider reaches the brain as a slider with a handle, whatever words it carries: which one is the
    /// player's time is the brain's choice, proven later by what the slider does.
    func testEverySliderIsOfferedWhateverItsLabel() {
        let element = AXUIElementCreateApplication(42)
        let page = browser([
            text("Volume"),
            WindowNode(role: "AXSlider", value: "0.1", element: element),
            WindowNode(role: "AXSlider", title: "Adjustment", description: " Audio  Volume ", value: "0.3", element: element),
            WindowNode(role: "AXSlider", value: "0.4", titleElement: "Lautstärke", element: element),
            WindowNode(role: "AXSlider", title: "Volume 2 progress", value: "0.6", element: element),
        ])
        let look = WindowEyes.look(window: page, bundleID: "com.google.Chrome")
        XCTAssertEqual(look.page.elements.map(\.role), ["slider", "slider", "slider", "slider"])
        XCTAssertEqual(look.page.elements.first?.name, "Volume")
        XCTAssertEqual(look.page.elements.map(\.value), ["0.1", "0.3", "0.4", "0.6"])
        XCTAssertEqual(look.handles.keys.sorted(), [1, 2, 3, 4])
    }

    /// Of a page with very many controls, every field is listed and the rest up to the limit, in the page's order;
    /// the page says there is more.
    func testAVeryLongPageKeepsEveryFieldAndSaysItIsCut() {
        let buttons = (0..<(WindowEyes.maxElements + 50)).map { button("Label \($0)") }
        let page = browser(buttons + [field("Reply")])
        let look = WindowEyes.look(window: page, bundleID: "company.thebrowser.dia")
        XCTAssertTrue(look.page.truncated)
        XCTAssertEqual(look.page.elements.count, WindowEyes.maxElements)
        XCTAssertEqual(look.page.elements.last?.name, "Reply")
        XCTAssertEqual(look.page.elements.map(\.index), Array(1...WindowEyes.maxElements))
    }

    /// The text shown each step is cut; the whole text, which search_page and extract read, is not.
    func testTheTextShownIsCutAndTheWholeTextIsKept() {
        let long = String(repeating: "word ", count: 3_000)
        let look = WindowEyes.look(window: browser([text(long), text("the end")]), bundleID: "company.thebrowser.dia")
        XCTAssertTrue(look.page.textCut)
        XCTAssertEqual(look.page.text.count, WindowEyes.maxText)
        XCTAssertTrue(look.fullText.hasSuffix("the end"))
    }

    /// Of several pages in one window, the biggest is the one the user looks at (a side panel is smaller).
    func testTheBiggestPageOfAWindowIsTheOne() {
        let window = WindowNode(role: "AXWindow", title: "Mail", children: [
            WindowNode(role: "AXWebArea", url: "https://side.example.com", area: 10_000, children: [text("side")]),
            WindowNode(role: "AXWebArea", url: "https://mail.example.com", area: 900_000, children: [text("main")]),
        ])
        let look = WindowEyes.look(window: window, bundleID: "com.google.Chrome")
        XCTAssertEqual(look.page.url, "https://mail.example.com")
        XCTAssertEqual(look.page.text, "main")
    }
}
