import AppKit
import ApplicationServices
import Carbon
import CryptoKit

/// One element of the window the user is looking at, as the window's eyes read it through the Accessibility API
/// (ITER-084). Its value is read only for a field that takes text and is no secret one; a test builds one by hand.
struct WindowNode: @unchecked Sendable {
    var role: String
    var subrole: String? = nil
    var title: String? = nil
    var description: String? = nil
    var value: String? = nil
    var placeholder: String? = nil
    /// The words of the element its `AXTitleUIElement` names.
    var titleElement: String? = nil
    var enabled = true
    var protectedContent = false
    var identity: WindowControlIdentity?
    /// Its value can be set: a text field, a text area, an editable region of a page.
    var editable = false
    /// The press is among its actions; otherwise the hands click it where it is shown.
    var pressable = false
    /// A page's own address (`AXURL` of a web area).
    var url: String? = nil
    /// A page's size on screen, to tell the page from a side panel.
    var area: Double = 0
    var children: [WindowNode] = []
    var hasUnobservedRows = false
    /// The live element; nil in a node made by hand.
    var element: AXUIElement? = nil
}

/// What the eyes saw: the window as the brain reads a page, the live element of each control by its index, and the
/// window's whole text for `search_page` and `extract`.
struct WindowLook: @unchecked Sendable {
    let page: ObservedPage
    let handles: [Int: WindowHandle]
    let fullText: String
    var desktopWindows: [Int: WindowDestination] = [:]
    var hasWebArea = false
}

/// The eyes on the window the user is looking at (ITER-084): a browser's window is its page — never its address
/// bar or toolbar — and any other app's is the whole window. Fields show what they hold, the user's draft included;
/// a secret field is listed, marked, without its value; a control is named by what a person reads on or before it.
enum WindowEyes {
    static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]
    static let windowFrameButtons: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"]
    /// What a press role is called for the brain.
    static let pressRoles: [String: String] = [
        "AXButton": "button", "AXLink": "link", "AXCheckBox": "checkbox", "AXRadioButton": "radio",
        "AXPopUpButton": "button", "AXMenuButton": "button", "AXMenuItem": "menuitem", "AXDisclosureTriangle": "button",
    ]
    static let customActionRoles: Set<String> = ["AXGroup", "AXImage", "AXCanvas"]

    private struct WebRegion {
        let label: String
        let reference: UserWindowRef?
    }

    private static func hasNamedAction(_ node: WindowNode) -> Bool {
        customActionRoles.contains(node.role) && node.pressable && !node.editable
            && (words(node.title) ?? words(node.description) ?? words(node.titleElement)) != nil
    }
    /// The most controls listed in one look; every field is among them.
    static let maxElements = 400
    /// The most of the window's text shown each step, as a page's (`HereEyes.maxText`).
    static let maxText = 6_000
    /// The most of the window's text `search_page` and `extract` read.
    static let maxFullText = 200_000
    /// How far up from a field its nearest text is looked for (`HereEyes.maxClimb`).
    static let maxClimb = 4

    /// Words that make a field a secret one even when the app does not mark it so — a one-time code, a card's
    /// number in a plain text field (review). Only ever a veto: such a field's value is never read and nothing is
    /// typed into it; a field without them is not thereby safe.
    static let secretWords = ["password", "passcode", "passwort", "contrase\u{00F1}a", "mot de passe", "one-time",
                              "one time", "otp", "verification code", "security code", "sms code", "2fa", "pin",
                              "cvv", "cvc", "card number", "credit card", "iban", "routing number", "account number",
                              "social security", "ssn"]

    static func soundsSecret(_ words: String?) -> Bool {
        guard let text = words?.lowercased(), !text.isEmpty else { return false }
        return secretWords.contains { word in
            text.range(of: "\\b" + NSRegularExpression.escapedPattern(for: word) + "\\b", options: .regularExpression) != nil
        }
    }

    static func look(window: WindowNode, bundleID: String?) -> WindowLook {
        let page = Self.page(in: window)
        let root = page ?? window
        var controls: [(node: WindowNode, name: String, field: Bool, region: WebRegion?)] = []
        var texts: [String] = []
        var hasUnobservedRows = false
        func visit(_ node: WindowNode, chain: [(parent: WindowNode, index: Int)], region: WebRegion?) {
            if node.protectedContent && !textRoles.contains(node.role) { return }
            // The window's own frame buttons: closing a window stays the user's, as Cmd-W does.
            if let subrole = node.subrole, windowFrameButtons.contains(subrole) { return }
            hasUnobservedRows = hasUnobservedRows || node.hasUnobservedRows
            let region = page == nil ? nil : webRegion(at: node, inherited: region)
            if textRoles.contains(node.role) || (node.editable && node.role != "AXWebArea") {
                let named = name(of: node, chain: chain)
                controls.append((node, named, true, nil))
                // What a field holds is part of the window's text too: extract and search_page read it whole.
                if !isSecret(node, named: named), let held = words(node.value) { texts.append("[\(named)] \(held)") }
                return
            }
            // Listed whether or not it names the press among its actions: web pages' buttons seldom do (measured
            // 2026-11-19: 4 of Dia's 529), nor Telegram's; the hands press it as a person clicks it.
            if pressRoles[node.role] != nil || (page != nil && node.role == "AXSlider" && node.value != nil) {
                // A web button's own label is evidence. Neighboring text can belong to a timer or another control.
                let namingChain = page != nil && node.role == "AXButton" ? [] : chain
                controls.append((node, name(of: node, chain: namingChain), false, region))
                return
            }
            if node.role == "AXStaticText", let shown = words(node.value) ?? words(node.title) {
                texts.append(shown)
                if page != nil, WindowPlaybackReading.clock(shown) != nil { controls.append((node, shown, false, region)) }
                return
            }
            if page != nil, hasNamedAction(node) { controls.append((node, name(of: node, chain: chain), false, region)) }
            for (index, child) in node.children.enumerated() {
                visit(child, chain: chain + [(node, index)], region: region)
            }
        }
        visit(root, chain: [], region: nil)
        // Every field, then the presses up to the limit, in the window's order.
        let fields = controls.filter(\.field).count
        var pressesLeft = max(0, maxElements - fields)
        let kept = controls.filter { control in
            if control.field { return true }
            guard pressesLeft > 0 else { return false }
            pressesLeft -= 1
            return true
        }.prefix(maxElements)
        var elements: [ObservedElement] = []
        var handles: [Int: WindowHandle] = [:]
        var loginForm = false
        for (place, control) in kept.enumerated() {
            let index = place + 1
            let node = control.node
            let secret = control.field && isSecret(node, named: control.name)
            loginForm = loginForm || secret
            let observedRole = pressRoles[node.role] ?? (node.role == "AXSlider" ? "slider"
                : node.role == "AXStaticText" ? "timer" : "action")
            var element = ObservedElement(
                index: index, key: index, role: control.field ? (node.role == "AXComboBox" ? "combobox" : "textbox")
                    : observedRole,
                name: control.name, text: control.field ? "" : control.name, href: nil,
                inputType: secret ? "password" : nil, heading: nil, region: .main, inViewport: true, context: control.region?.label,
                formAction: nil, formMethod: nil, formSubmitLabel: nil, options: nil,
                checked: nil, value: (control.field && !secret) || observedRole == "slider" || observedRole == "timer" ? node.value : nil)
            element.touchesSecret = secret
            element.disabled = node.enabled ? nil : true
            elements.append(element)
            if let live = node.element, !secret {
                handles[index] = WindowHandle(element: live, id: index, identity: node.identity,
                                              playbackRegion: control.region?.reference)
            }
        }
        let whole = texts.joined(separator: "\n")
        let shown = String(whole.prefix(maxText))
        let address = page?.url ?? "app:" + (bundleID ?? "unknown")
        var observed = ObservedPage(url: address, title: words(window.title) ?? "",
                                    truncated: hasUnobservedRows || controls.count > kept.count,
                                    flags: PageFlags(loginForm: loginForm, paymentForm: false), elements: elements,
                                    text: shown)
        observed.textCut = hasUnobservedRows || shown.count < whole.count
        return WindowLook(page: observed, handles: handles, fullText: String(whole.prefix(maxFullText)),
                          hasWebArea: page != nil)
    }

    /// A secret field: marked so by the app, or named so by its own words or the words a person reads by it.
    static func isSecret(_ node: WindowNode, named: String) -> Bool {
        node.protectedContent || node.subrole == "AXSecureTextField" || soundsSecret(named) || soundsSecret(node.title)
            || soundsSecret(node.description) || soundsSecret(node.placeholder) || soundsSecret(node.titleElement)
    }

    /// The page of a browser's window: its biggest web area — a side panel is smaller; nil for any other app.
    static func page(in window: WindowNode) -> WindowNode? {
        var areas: [WindowNode] = []
        func find(_ node: WindowNode) {
            if node.role == "AXWebArea" { areas.append(node); return }
            node.children.forEach(find)
        }
        find(window)
        return areas.max { $0.area < $1.area }
    }

    /// Passive observations convey control labels only. They never expose field values or action indexes.
    static func webControlLabels(in page: WindowNode, isVisible: (WindowNode) -> Bool) -> [String] {
        var labels: [String] = []
        func collect(_ node: WindowNode, region: WebRegion?) {
            guard labels.count < 48, !node.protectedContent, !node.editable else { return }
            let region = webRegion(at: node, inherited: region)
            if hasNamedAction(node) { appendLabel(node, region: region) }
            if node.role == "AXButton" || node.role == "AXToggle" || node.role == "AXCheckBox" || node.role == "AXSlider" {
                appendLabel(node, region: region)
                return
            }
            for child in node.children { collect(child, region: region) }
        }
        func appendLabel(_ node: WindowNode, region: WebRegion?) {
            let label = name(of: node, chain: [])
            if node.enabled, !label.isEmpty, !isSecret(node, named: label), isVisible(node) {
                let control = String(label.prefix(100))
                labels.append(region.map { "\(control) in \($0.label)" } ?? control)
            }
        }
        collect(page, region: nil)
        return labels
    }

    private static func webRegion(at node: WindowNode, inherited: WebRegion?) -> WebRegion? {
        guard WindowPlaybackGroups.isRegion(role: node.role, subrole: node.subrole) else { return inherited }
        guard let label = words(node.title) ?? words(node.description) ?? words(node.titleElement),
              !isSecret(node, named: label) else { return nil }
        let shown = String(label.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(80))
        return WebRegion(label: shown, reference: node.element.map(UserWindowRef.init(element:)))
    }

    /// The words that name a control: its title, its description, the element that titles it, the words inside it
    /// — else, for a field, the nearest text before it, else its placeholder. Nameless stays nameless.
    static func name(of node: WindowNode, chain: [(parent: WindowNode, index: Int)]) -> String {
        if let named = words(node.title) ?? words(node.description) ?? words(node.titleElement) { return named }
        if !textRoles.contains(node.role), !node.editable, let inside = innerText(node) { return inside }
        return nearestText(before: chain) ?? words(node.placeholder) ?? ""
    }

    private static func innerText(_ node: WindowNode) -> String? {
        for child in node.children {
            if child.role == "AXStaticText", let shown = words(child.value) ?? words(child.title) { return shown }
            if let inner = innerText(child) { return inner }
        }
        return nil
    }

    private static func nearestText(before chain: [(parent: WindowNode, index: Int)]) -> String? {
        for level in chain.indices.reversed().prefix(maxClimb) {
            let (parent, index) = chain[level]
            guard let nearest = parent.children[..<index].last(where: { $0.role != "AXImage" }) else { continue }
            return nearest.role == "AXStaticText" ? words(nearest.value) ?? words(nearest.title) : nil
        }
        return nil
    }

    static func words(_ text: String?) -> String? { HereEyes.words(text) }
}

/// Reads the window of an app through the Accessibility API (ITER-084), bounded as the form-filler's eyes are: a
/// field's value is asked for only once its role says it takes text and it is no secret field. Never on the main
/// thread: the window may be this process's own.
enum WindowReader {
    static let maxNodes = 5_000
    static let maxDepth = 64
    static let readTime: TimeInterval = 3
    static let maxWords = 4_000

    /// The focused window of `pid`, else its main one, else the first; nil when it has none.
    static func window(of pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, HereEyes.messagingTimeout)
        // Chromium shows its pages' elements to an assistant that asks (measured 2026-11-19: Dia and Chrome).
        AccessibilityAccess.requestManual(on: app)
        return HereEyes.window(focused: element(app, kAXFocusedWindowAttribute), main: element(app, kAXMainWindowAttribute),
                               windows: elements(app, kAXWindowsAttribute))
    }

    static func read(_ window: AXUIElement, includeValue: Bool = true) -> WindowNode {
        var left = maxNodes
        return node(window, depth: 0, left: &left, until: Date().addingTimeInterval(readTime), includeValue: includeValue)
    }

    private static let attributesRead: [String] = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute,
                                                   kAXDescriptionAttribute, kAXEnabledAttribute, kAXChildrenAttribute,
                                                   kAXPlaceholderValueAttribute as String, kAXTitleUIElementAttribute,
                                                   kAXIdentifierAttribute as String,
                                                   NSAccessibility.Attribute.containsProtectedContent.rawValue]

    static func identity(of element: AXUIElement, includeValue: Bool = true,
                         matching expected: WindowControlIdentity? = nil) -> WindowControlIdentity? {
        var left = 1
        var metadata = expected
        metadata?.valueDigest = nil
        return node(element, depth: 0, left: &left, until: .now, inTree: false, includeValue: includeValue,
                    expectedMetadata: metadata).identity
    }

    private static func node(_ element: AXUIElement, depth: Int, left: inout Int, until end: Date,
                             inTree: Bool = true, includeValue: Bool = true,
                             expectedMetadata: WindowControlIdentity? = nil, insideWebArea: Bool = false) -> WindowNode {
        left -= 1
        var values: CFArray?
        _ = AXUIElementCopyMultipleAttributeValues(element, attributesRead as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0),
                                                   &values)
        let got = (values as? [AnyObject]) ?? []
        func at(_ index: Int) -> AnyObject? { index < got.count ? got[index] : nil }
        var node = WindowNode(role: at(0) as? String ?? "")
        node.subrole = at(1) as? String
        node.title = bounded(at(2) as? String)
        node.description = bounded(at(3) as? String)
        node.enabled = at(4) as? Bool ?? true
        node.placeholder = bounded(at(6) as? String)
        node.protectedContent = (at(9) as? NSNumber)?.boolValue == true || node.subrole == "AXSecureTextField"
        if !node.protectedContent, let titled = at(7), CFGetTypeID(titled) == AXUIElementGetTypeID() {
            let titler = titled as! AXUIElement
            let value = includeValue ? string(titler, kAXValueAttribute) : nil
            node.titleElement = bounded(value ?? string(titler, kAXTitleAttribute))
        }
        node.element = element
        // A field's value is never read when the app marks it secret or its own words — or its label's — name a
        // secret (review).
        let secret = WindowEyes.isSecret(node, named: "")
        if inTree, includeValue, node.role == "AXSlider", !secret, let value = sliderRange(of: element) {
            node.value = String(value.position)
        }
        if inTree, node.role == "AXStaticText", !secret {
            node.value = bounded(string(element, kAXValueAttribute))
        } else if WindowEyes.textRoles.contains(node.role) || node.role == "AXGroup" {
            var settable: DarwinBoolean = false
            AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable)
            // A group takes text only when it is a text region — it has a selection range: Chromium marks the
            // value of plain groups settable too (measured 2026-11-19: 59 of a page's groups, none a field).
            node.editable = WindowEyes.textRoles.contains(node.role)
                || (settable.boolValue && attribute(element, kAXSelectedTextRangeAttribute) != nil)
        }
        let press = WindowEyes.pressRoles[node.role] != nil
        let custom = WindowEyes.customActionRoles.contains(node.role) && !node.editable && !secret
            && (node.title ?? node.description ?? node.titleElement) != nil
        if (inTree && press) || (custom && (inTree || expectedMetadata != nil)) {
            var actions: CFArray?
            _ = AXUIElementCopyActionNames(element, &actions)
            node.pressable = ((actions as? [String]) ?? []).contains(kAXPressAction)
        }
        if !secret, node.editable || press || (custom && node.pressable) {
            var identity = WindowControlIdentity(role: node.role, subrole: node.subrole, title: at(2) as? String,
                                                 description: at(3) as? String, identifier: at(8) as? String,
                                                 placeholder: at(6) as? String, titleElement: node.titleElement,
                                                 enabled: node.enabled, valueDigest: nil)
            guard expectedMetadata == nil || identity == expectedMetadata else { return node }
            // Read values only after the control is safe and its live identity still matches the look.
            let raw = includeValue ? attribute(element, kAXValueAttribute) : nil
            if node.editable { node.value = bounded(raw as? String) }
            let value = (raw as? String) ?? (raw as? NSNumber)?.stringValue
            identity.valueDigest = value.map { Data(SHA256.hash(data: Data($0.utf8))) }
            node.identity = identity
        }
        if inTree, node.role == "AXWebArea" {
            var url: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, "AXURL" as CFString, &url) == .success, let url {
                node.url = (url as? URL)?.absoluteString ?? (url as? String)
            }
            var size: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success, let size,
               CFGetTypeID(size) == AXValueGetTypeID() {
                var cg = CGSize.zero
                AXValueGetValue(size as! AXValue, .cgSize, &cg)
                node.area = Double(cg.width * cg.height)
            }
        }
        // A field is a leaf for the eyes; a secret field's insides are never read.
        guard inTree, !node.protectedContent, depth < maxDepth, !node.editable || (includeValue && node.role == "AXGroup"),
              let rawChildren = at(5) as? [AXUIElement] else {
            return node
        }
        let inWebArea = insideWebArea || node.role == "AXWebArea"
        let projection: [TableChild<AXUIElement>]?
        if includeValue, !inWebArea, node.role == "AXTable", rawChildren.count > WindowEyes.maxElements,
           left > 0, Date() < end, !Task.isCancelled,
           let visible = attribute(element, kAXVisibleRowsAttribute) as? [AXUIElement], !visible.isEmpty,
           Date() < end, let rows = attribute(element, kAXRowsAttribute) as? [AXUIElement] {
            let roleDeadline = min(end, Date().addingTimeInterval(TimeInterval(HereEyes.messagingTimeout)))
            projection = visibleTableChildren(rawChildren, rows: rows, visibleRows: visible, roleProbeBudget: left / 2) { row in
                guard left > 0, Date() < roleDeadline, !Task.isCancelled else { return false }
                left -= 1
                return string(row, kAXRoleAttribute) == "AXRow"
            }
        } else {
            projection = nil
        }
        node.hasUnobservedRows = projection != nil
        for child in projection ?? rawChildren.map(TableChild.element) {
            guard left > 0, Date() < end else { break }
            switch child {
            case .element(let element):
                node.children.append(self.node(element, depth: depth + 1, left: &left, until: end,
                                               includeValue: includeValue, insideWebArea: inWebArea))
            case .rowBoundary:
                node.children.append(WindowNode(role: "AXRow"))
            }
        }
        return node
    }

    enum TableChild<Child: Hashable>: Equatable {
        case element(Child)
        case rowBoundary
    }

    /// Native tables can expose thousands of offscreen rows before the neighboring editor. Read their viewport
    /// in the original order and keep supplementary children such as headers. A skipped run of rows still
    /// separates its neighbors when a field looks for a preceding label.
    static func visibleTableChildren<Child: Hashable>(_ children: [Child], rows: [Child], visibleRows: [Child],
                                                      roleProbeBudget: Int, isRow: (Child) -> Bool) -> [TableChild<Child>]? {
        let allRows = Set(rows)
        let visible = Set(visibleRows)
        let allChildren = Set(children)
        guard allRows.count > WindowEyes.maxElements, !visible.isEmpty, visible.isStrictSubset(of: allRows),
              allRows.isSubset(of: allChildren), allRows.count - visible.count <= roleProbeBudget,
              visible.count == visibleRows.count, allRows.count == rows.count, allChildren.count == children.count else {
            return nil
        }
        var retained: [TableChild<Child>] = []
        var skippedRows = false
        for child in children {
            if allRows.contains(child), !visible.contains(child) {
                guard isRow(child) else { return nil }
                skippedRows = true
                continue
            }
            if skippedRows { retained.append(.rowBoundary) }
            skippedRows = false
            retained.append(.element(child))
        }
        return retained
    }

    static let keyMessagingTimeout: Float = 0.15

    static func keyFocus(of focused: AXUIElement, within window: AXUIElement, player: Bool, until deadline: ContinuousClock.Instant)
        -> (focus: WindowKeyFocus, webArea: AXUIElement?)? {
        guard ContinuousClock.now < deadline, !Task.isCancelled,
              AXUIElementSetMessagingTimeout(focused, keyMessagingTimeout) == .success else { return nil }
        var left = 1
        let control = node(focused, depth: 0, left: &left, until: .now, inTree: false, includeValue: false)
        var valueSettable: DarwinBoolean = false
        if player, !control.editable {
            AXUIElementIsAttributeSettable(focused, kAXValueAttribute as CFString, &valueSettable)
        }
        let editable = control.editable || (attribute(focused, "AXEditable") as? NSNumber)?.boolValue == true
            || (valueSettable.boolValue && attribute(focused, kAXSelectedTextRangeAttribute) != nil)
        let focus = WindowKeyFocus(role: control.role, editable: editable,
                                   protected: WindowEyes.isSecret(control, named: ""))
        guard !focus.protected, ContinuousClock.now < deadline, !Task.isCancelled else { return nil }
        if player {
            var actions: CFArray?
            guard AXUIElementCopyActionNames(focused, &actions) == .success,
                  !((actions as? [String]) ?? []).contains(kAXPressAction) else { return nil }
        }

        var at = focused
        var webArea: AXUIElement?
        for _ in 0..<16 {
            guard ContinuousClock.now < deadline, !Task.isCancelled,
                  AXUIElementSetMessagingTimeout(at, keyMessagingTimeout) == .success,
                  let role = string(at, kAXRoleAttribute), role != "AXSheet", role != "AXDialog",
                  role != "AXMenu", role != "AXMenuItem" else { return nil }
            let subrole = string(at, kAXSubroleAttribute)
            guard subrole != "AXDialog", subrole != "AXSystemDialog" else { return nil }
            if CFEqual(at, window) { return (focus, webArea) }
            if player, role == "AXWebArea", webArea == nil { webArea = at }
            guard let parent = element(at, kAXParentAttribute) else { return nil }
            at = parent
        }
        return nil
    }

    static func webAddress(of area: AXUIElement) -> String? {
        let raw = attribute(area, kAXURLAttribute)
        return (raw as? URL)?.absoluteString ?? (raw as? String)
    }

    static func isWebAddress(_ address: String) -> Bool {
        guard let scheme = URL(string: address)?.scheme?.lowercased() else { return false }
        return ["https", "http", "file"].contains(scheme)
    }

    /// A browser can expose the selected URL on its window while withholding the renderer's tree.
    static func requestWebAccessibility(of window: AXUIElement, pid: pid_t) -> String? {
        guard let address = ([window] + elements(window, kAXChildrenAttribute).prefix(8))
            .lazy.compactMap({ webAddress(of: $0) }).first(where: isWebAddress),
              !Task.isCancelled, !IsSecureEventInputEnabled() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        let enhanced = "AXEnhancedUserInterface"
        guard AXUIElementSetMessagingTimeout(app, keyMessagingTimeout) == .success,
              let current = attribute(app, enhanced) as? NSNumber else { return nil }
        if !current.boolValue {
            // Chromium applies the request before forwarding it to a superclass that can return Not Implemented.
            _ = AXUIElementSetAttributeValue(app, enhanced as CFString, kCFBooleanTrue)
            guard (attribute(app, enhanced) as? NSNumber)?.boolValue == true else { return nil }
        }
        return address
    }

    /// A window's document: the address of its page — its biggest web area, found within a bounded walk — else its
    /// title.
    static func document(of window: AXUIElement) -> String? {
        webDocument(of: window)?.url ?? string(window, kAXTitleAttribute)
    }

    static func webDocument(of window: AXUIElement) -> (url: String, element: AXUIElement)? {
        var queue = [window]
        var best: (url: String, element: AXUIElement, area: Double)?
        var seen = 0
        while !queue.isEmpty, seen < 2_000 {
            let element = queue.removeFirst()
            seen += 1
            if string(element, kAXRoleAttribute) == "AXWebArea" {
                var url: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, "AXURL" as CFString, &url) == .success, let url,
                   let address = (url as? URL)?.absoluteString ?? (url as? String) {
                    var size: CFTypeRef?
                    var area = 0.0
                    if AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success, let size,
                       CFGetTypeID(size) == AXValueGetTypeID() {
                        var cg = CGSize.zero
                        AXValueGetValue(size as! AXValue, .cgSize, &cg)
                        area = Double(cg.width * cg.height)
                    }
                    if best == nil || area > best!.area { best = (address, element, area) }
                }
                continue
            }
            queue += elements(element, kAXChildrenAttribute)
        }
        return best.map { ($0.url, $0.element) }
    }

    /// Certify an untitled native surface only after a complete small tree walk. A failed AX read is not evidence
    /// that the window lacks web content or a title.
    static func isUntitledNativeWindow(_ window: AXUIElement) -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(350)
        var pending = [window]
        var seen = 0
        while let element = pending.popLast() {
            guard seen < 256, ContinuousClock.now < deadline,
                  AXUIElementSetMessagingTimeout(element, keyMessagingTimeout) == .success,
                  let role = string(element, kAXRoleAttribute), role != "AXWebArea" else { return false }
            seen += 1
            var rawChildren: CFTypeRef?
            switch AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &rawChildren) {
            case .success:
                guard let children = rawChildren as? [AXUIElement] else { return false }
                pending.append(contentsOf: children)
            case .attributeUnsupported, .noValue:
                break
            default:
                return false
            }
        }
        guard ContinuousClock.now < deadline else { return false }
        var title: CFTypeRef?
        switch AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title) {
        case .attributeUnsupported, .noValue:
            return true
        case .success:
            return (title as? String)?.isEmpty == true
        default:
            return false
        }
    }

    static func bounds(of element: AXUIElement) -> CGRect? {
        guard let position = attribute(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = attribute(element, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent), extent.width > 0, extent.height > 0 else { return nil }
        return CGRect(origin: origin, size: extent)
    }

    static func sliderRange(of element: AXUIElement) -> WindowPlaybackReading? {
        let value = attribute(element, kAXValueAttribute)
        if let text = value as? String { return WindowPlaybackReading.sliderClock(text) }
        guard let minimum = attribute(element, kAXMinValueAttribute) as? NSNumber,
              let maximum = attribute(element, kAXMaxValueAttribute) as? NSNumber,
              let position = value as? NSNumber else { return nil }
        let lower = minimum.doubleValue, upper = maximum.doubleValue, current = position.doubleValue
        guard lower.isFinite, upper.isFinite, current.isFinite, lower < upper, lower <= current, current <= upper
        else { return nil }
        return WindowPlaybackReading(bounds: lower...upper, position: current)
    }

    /// Only groups below this live web area can bind a control and a timeline to the same player.
    static func webGroups(above element: AXUIElement, in webArea: AXUIElement, pid: pid_t) -> WindowPlaybackGroups? {
        var groups = WindowPlaybackGroups()
        var next = element
        for _ in 0..<16 {
            guard !Task.isCancelled, let metadata = safeComputerMetadata(next, ownedBy: pid),
                  let role = string(next, kAXRoleAttribute) else { return nil }
            if CFEqual(next, webArea) { return groups }
            if role == "AXWebArea" || role == kAXWindowRole { return nil }
            groups.append(UserWindowRef(element: next), role: role, subrole: metadata.subrole)
            guard let parent = self.element(next, kAXParentAttribute) else { return nil }
            next = parent
        }
        return nil
    }

    static func ordinaryWindow(_ element: AXUIElement) -> Bool {
        guard string(element, kAXRoleAttribute) == kAXWindowRole else { return false }
        let subrole = string(element, kAXSubroleAttribute)
        return subrole != kAXDialogSubrole && subrole != kAXSystemDialogSubrole
            && (attribute(element, kAXModalAttribute) as? NSNumber)?.boolValue != true
    }

    static func safeComputerElement(_ element: AXUIElement, ownedBy pid: pid_t) -> Bool {
        safeComputerMetadata(element, ownedBy: pid) != nil
    }

    private struct ComputerMetadata {
        let subrole: String?
    }

    private static func safeComputerMetadata(_ element: AXUIElement, ownedBy pid: pid_t) -> ComputerMetadata? {
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid,
              AXUIElementSetMessagingTimeout(element, keyMessagingTimeout) == .success else { return nil }
        var rawSubrole: CFTypeRef?
        let subrole: String?
        switch AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &rawSubrole) {
        case .success:
            guard let value = rawSubrole as? String, value != kAXSystemDialogSubrole,
                  value != kAXSecureTextFieldSubrole else { return nil }
            subrole = value
        case .attributeUnsupported, .noValue:
            subrole = nil
        default:
            return nil
        }
        var protected: CFTypeRef?
        let attribute = NSAccessibility.Attribute.containsProtectedContent.rawValue
        switch AXUIElementCopyAttributeValue(element, attribute as CFString, &protected) {
        case .success:
            guard (protected as? NSNumber)?.boolValue == false else { return nil }
        case .attributeUnsupported, .noValue:
            break
        default:
            return nil
        }
        return ComputerMetadata(subrole: subrole)
    }

    static func hasNoAttachedDialog(_ window: AXUIElement) -> Bool {
        var children: CFTypeRef?
        switch AXUIElementCopyAttributeValue(window, kAXChildrenAttribute as CFString, &children) {
        case .noValue:
            return true
        case .success:
            guard let children = children as? [AXUIElement], children.count <= 64 else { return false }
            let deadline = ContinuousClock.now + .milliseconds(250)
            return children.allSatisfy {
                guard ContinuousClock.now < deadline, AXUIElementSetMessagingTimeout($0, keyMessagingTimeout) == .success,
                      let role = string($0, kAXRoleAttribute) else { return false }
                return role != kAXSheetRole && role != "AXDialog"
            }
        default:
            return false
        }
    }

    static func matchingWindow(_ record: WindowInventory.Record, in app: AXUIElement,
                               until deadline: ContinuousClock.Instant) -> UserWindowRef? {
        // Some apps expose the focused or main window but return an empty AXWindows list.
        let primary = [element(app, kAXFocusedWindowAttribute), element(app, kAXMainWindowAttribute)].compactMap { $0 }
        let listed = elements(app, kAXWindowsAttribute)
        guard listed.count <= 128 else { return nil }
        var match: UserWindowRef?
        for candidate in primary + listed {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
            if let match, CFEqual(candidate, match.element) { continue }
            var pid: pid_t = 0
            guard AXUIElementGetPid(candidate, &pid) == .success, pid == record.pid,
                  AXUIElementSetMessagingTimeout(candidate, keyMessagingTimeout) == .success,
                  bounds(of: candidate) == record.bounds, ordinaryWindow(candidate) else { continue }
            guard match == nil else { return nil }
            match = UserWindowRef(element: candidate)
        }
        return match
    }

    static func menuTitles(of pid: pid_t) -> [String] {
        let app = AXUIElementCreateApplication(pid)
        let deadline = ContinuousClock.now + .seconds(1)
        // AX timeouts belong to each reference. A busy app must not add a full timeout per menu title.
        let timeout: Float = 0.15
        guard AXUIElementSetMessagingTimeout(app, timeout) == .success,
              let bar = element(app, kAXMenuBarAttribute),
              AXUIElementSetMessagingTimeout(bar, timeout) == .success else { return [] }
        var titles: [String] = []
        var skipSystemMenu = true
        for item in elements(bar, kAXChildrenAttribute).prefix(32) {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { break }
            guard AXUIElementSetMessagingTimeout(item, timeout) == .success,
                  string(item, kAXRoleAttribute) == kAXMenuBarItemRole else { continue }
            if skipSystemMenu {
                skipSystemMenu = false
                continue
            }
            guard let title = string(item, kAXTitleAttribute), !title.isEmpty else { continue }
            titles.append(String(menuTitle(title).prefix(96)))
        }
        return titles
    }

    static func menuTitle(_ title: String) -> String {
        title.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    enum ElementRead {
        case value(AXUIElement?)
        case unavailable
    }

    static func readElement(_ of: AXUIElement, _ attribute: String, allowUnsupported: Bool = false) -> ElementRead {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(of, attribute as CFString, &value) {
        case .success:
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return .unavailable }
            return .value(value as! AXUIElement)
        case .noValue:
            return .value(nil)
        case .attributeUnsupported where allowUnsupported:
            return .value(nil)
        default:
            return .unavailable
        }
    }

    static func element(_ of: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard case .value(let value) = readElement(of, attribute) else { return nil }
        return value
    }

    static func elements(_ of: AXUIElement, _ attribute: String) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(of, attribute as CFString, &value) == .success else { return [] }
        return (value as? [AXUIElement]) ?? []
    }

    static func attribute(_ of: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(of, name as CFString, &value) == .success ? value : nil
    }

    static func string(_ of: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(of, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func bounded(_ text: String?) -> String? { text.map { String($0.prefix(maxWords)) } }
}
