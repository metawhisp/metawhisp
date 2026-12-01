import XCTest
@testable import MetaWhisp

/// ITER-084 — the eyes on a real app's window, run by hand: `METAWHISP_WINDOW_PROBE_PID=<pid> swift test --filter
/// WindowEyesLiveTests`. Read only — nothing is pressed or typed. It prints counts and the controls' names, never
/// the window's text.
final class WindowEyesLiveTests: XCTestCase {
    func testReadsTheWindowOfAnApp() throws {
        guard let raw = ProcessInfo.processInfo.environment["METAWHISP_WINDOW_PROBE_PID"], let pid = pid_t(raw) else {
            throw XCTSkip("set METAWHISP_WINDOW_PROBE_PID to read an app's window")
        }
        let window = try XCTUnwrap(WindowReader.window(of: pid), "the app shows no window")
        let started = Date()
        let node = WindowReader.read(window)
        let look = WindowEyes.look(window: node, bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier)
        var roles: [String: (all: Int, press: Int, edit: Int)] = [:]
        func count(_ n: WindowNode) {
            var c = roles[n.role] ?? (0, 0, 0)
            c.all += 1; if n.pressable { c.press += 1 }; if n.editable { c.edit += 1 }
            roles[n.role] = c
            n.children.forEach(count)
        }
        count(node)
        print("[WindowProbe] tree: " + roles.sorted { $0.value.all > $1.value.all }.prefix(10)
            .map { "\($0.key)=\($0.value.all)/p\($0.value.press)/e\($0.value.edit)" }.joined(separator: " "))
        if let button = WindowEyesLiveTests.first("AXButton", in: node), let live = button.element {
            var names: CFArray?
            let err = AXUIElementCopyActionNames(live, &names)
            print("[WindowProbe] a button's actions: \(err.rawValue) \((names as? [String]) ?? [])")
        }
        let fields = look.page.elements.filter { $0.role == "textbox" || $0.role == "combobox" }
        print("[WindowProbe] read in \(String(format: "%.2f", Date().timeIntervalSince(started)))s url=\(look.page.url.prefix(60)) "
              + "elements=\(look.page.elements.count) truncated=\(look.page.truncated) fields=\(fields.count) "
              + "text=\(look.fullText.count) chars handles=\(look.handles.count)")
        for field in fields.prefix(8) {
            print("[WindowProbe] field [\(field.index)] \(field.role) name=\(field.name.prefix(40)) "
                  + "holds=\(field.value?.count ?? -1) chars secret=\(field.touchesSecret)")
        }
        print("[WindowProbe] presses: " + look.page.elements.filter { $0.role != "textbox" }.prefix(25)
            .map { "\($0.role):\($0.name.prefix(24))" }.joined(separator: " | "))
        XCTAssertFalse(look.page.elements.isEmpty)
    }

    static func first(_ role: String, in node: WindowNode) -> WindowNode? {
        if node.role == role { return node }
        for child in node.children { if let found = first(role, in: child) { return found } }
        return nil
    }
}
