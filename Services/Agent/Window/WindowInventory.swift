import CoreGraphics
import Foundation

/// Desktop windows come from the window server, even when their apps do not list them through Accessibility.
enum WindowInventory {
    struct Record: Equatable, Sendable {
        let id: Int
        let pid: pid_t
        let bounds: CGRect
        let layer: Int
        let title: String
    }

    struct Entry {
        let record: Record
        var display: BrainWindow
    }

    private static let protectedApps: Set<String> = [
        "com.apple.passwords", "com.apple.keychainaccess", "com.agilebits.onepassword7", "com.1password.1password",
        "com.bitwarden.desktop", "com.apple.systempreferences", "com.apple.systemsettings", "com.apple.securityagent",
        "com.apple.coreautha", "com.apple.loginwindow",
        // TASK-3.11 — terminals, script runners and the process list: there a typed line or a press runs a command
        // or ends a process, so an act left to the user could be reached through them.
        "com.apple.terminal", "com.apple.activitymonitor", "com.apple.scripteditor2", "com.apple.automator",
        "com.googlecode.iterm2", "dev.warp.warp-stable", "net.kovidgoyal.kitty", "org.alacritty",
        "com.github.wez.wezterm", "com.mitchellh.ghostty", "co.zeit.hyper",
    ]

    static func mayList(bundleID: String?) -> Bool {
        guard let bundleID, !bundleID.isEmpty else { return false }
        return !protectedApps.contains(bundleID.lowercased())
    }

    /// The system lists the main display first. Bounds use the same global coordinates as the window server.
    static func activeDisplays() -> [ActiveAppCaptureFilter.DisplayRef] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        var found: UInt32 = 0
        guard CGGetActiveDisplayList(count, &ids, &found) == .success else { return [] }
        return ids.prefix(Int(found)).map { .init(id: $0, frame: CGDisplayBounds($0)) }
    }

    static func entries(in rows: [[String: Any]], apps: [pid_t: String],
                        focused: (pid: pid_t, bounds: CGRect, title: String)?,
                        displays: [ActiveAppCaptureFilter.DisplayRef] = []) -> [Entry] {
        var windows = rows.compactMap { row -> (entry: Entry, matchesFocus: Bool)? in
            guard let record = record(in: row), let app = apps[record.pid] else { return nil }
            let onScreen = row[kCGWindowIsOnscreen as String] as? Bool ?? false
            let matchesFocus = onScreen && focused?.pid == record.pid && focused?.bounds == record.bounds
            guard record.layer == 0 || matchesFocus else { return nil }
            let monitor = onScreen ? ActiveAppCaptureFilter.displayContaining(record.bounds, displays: displays) : nil
            let monitorIndex = monitor.flatMap { displays.firstIndex(of: $0) }.map { $0 + 1 }
            let display = BrainWindow(id: record.id, app: app, title: record.title, current: false,
                                      onScreen: onScreen, monitorIndex: monitorIndex)
            return (Entry(record: record, display: display), matchesFocus)
        }
        let matches = windows.indices.filter { windows[$0].matchesFocus }
        if matches.count == 1, let index = matches.first, let focused {
            let shown = windows[index].entry.display
            windows[index].entry.display = BrainWindow(id: shown.id, app: shown.app,
                                                        title: shown.title.isEmpty ? focused.title : shown.title,
                                                        current: true, onScreen: shown.onScreen,
                                                        monitorIndex: shown.monitorIndex)
        }
        return windows.map(\.entry)
    }

    static func isCurrent(_ record: Record, in rows: [[String: Any]], requiringOnScreen: Bool = false) -> Bool {
        let records = rows.compactMap(Self.record(in:))
        let matches = records.filter { $0.id == record.id }
        guard matches.count == 1, matches.first == record else { return false }
        if requiringOnScreen, !rows.contains(where: {
            $0[kCGWindowNumber as String] as? Int == record.id && $0[kCGWindowIsOnscreen as String] as? Bool == true
        }) { return false }
        // An unrelated accessibility window could have the same geometry as the selected server window.
        return records.filter { $0.pid == record.pid && $0.bounds == record.bounds }.count == 1
    }

    /// Exact-window point check adapted from Peekaboo's ForegroundModifierClickExecutor (MIT, cd4b64318a09).
    static func permitsPointer(_ point: CGPoint, in record: Record, rows: [[String: Any]]) -> Bool {
        point.x.isFinite && point.y.isFinite && record.bounds.contains(point)
            && isCurrent(record, in: rows, requiringOnScreen: true)
    }

    static func records(in rows: [[String: Any]], ownedBy pid: pid_t) -> [Record] {
        rows.compactMap(Self.record(in:)).filter { $0.pid == pid }
    }

    static func coveringBounds(in rows: [[String: Any]]) -> [CGRect] {
        rows.compactMap { row in
            guard (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0 else { return nil }
            return record(in: row)?.bounds
        }
    }

    private static func record(in row: [String: Any]) -> Record? {
        guard let layer = row[kCGWindowLayer as String] as? Int,
              let id = row[kCGWindowNumber as String] as? Int, id > 0, UInt32(exactly: id) != nil,
              let pid = row[kCGWindowOwnerPID as String] as? pid_t,
              let rectangle = row[kCGWindowBounds as String] as? [String: Any],
              let bounds = CGRect(dictionaryRepresentation: rectangle as CFDictionary),
              !bounds.isEmpty, !bounds.isInfinite else { return nil }
        return Record(id: id, pid: pid, bounds: bounds, layer: layer, title: row[kCGWindowName as String] as? String ?? "")
    }
}
