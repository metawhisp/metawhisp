import AppKit
import Darwin
import SwiftData
import SwiftUI
import XCTest
@testable import MetaWhisp

/// TASK-63 — the MetaChat hang, looked for in a real, visible window. Off by default: each case shows a key window
/// on the main screen, so it runs only with `MW_VISIBLE_PROBE=1`, on an idle Mac with the screen awake.
///
/// One test is one case on one history size, meant to run in its own process: a hang ends that process at the
/// 60 s cap and the other cases still run. A background thread pings the main queue every 100 ms and keeps the
/// longest wait. A wait over 5 s takes `/usr/bin/sample` of this process while the main thread is still stuck,
/// and the case fails with the wait's length.
///
/// Environment:
/// - `MW_VISIBLE_PROBE=1` runs it.
/// - `MW_VISIBLE_PROBE_LABEL`: the build under test (for example `v153` or `head`), the first part of each label.
/// - `MW_VISIBLE_PROBE_OUT`: the folder for `visible-probe-results.txt` (one line per case) and
///   `visible-hang-<label>.txt` (the sample). Default: the temporary folder.
///
/// A send that is answered needs a ChatView that hands a send with no app behind it to this probe (the
/// `MetaWhisp.visibleProbeSend` notification, while `MW_VISIBLE_PROBE_ANSWERS` is set). A build without that hand-off
/// refuses the send, and the case's line says `answered=no`.
@MainActor
final class ChatVisibleHangProbe: XCTestCase {

    enum Case: String {
        case appear, send, refusedSend, showEarlier, earlierThenSend, wheel
    }

    func testAppear495() throws { try run(.appear, messages: 495) }
    func testAppear1000() throws { try run(.appear, messages: 1000) }
    func testSend495() throws { try run(.send, messages: 495) }
    func testSend1000() throws { try run(.send, messages: 1000) }
    func testRefusedSend495() throws { try run(.refusedSend, messages: 495) }
    func testRefusedSend1000() throws { try run(.refusedSend, messages: 1000) }
    func testShowEarlier495() throws { try run(.showEarlier, messages: 495) }
    func testShowEarlier1000() throws { try run(.showEarlier, messages: 1000) }
    func testEarlierThenSend495() throws { try run(.earlierThenSend, messages: 495) }
    func testEarlierThenSend1000() throws { try run(.earlierThenSend, messages: 1000) }
    func testWheel495() throws { try run(.wheel, messages: 495) }
    func testWheel1000() throws { try run(.wheel, messages: 1000) }

    /// The question of the send that hung on 1.5.3: 165 characters.
    static let question = String(String(repeating: "What did I say about the release plan and who owns the next step? ", count: 3)
        .prefix(164)) + "?"

    // MARK: - A case

    private func run(_ kase: Case, messages count: Int) throws {
        let env = ProcessInfo.processInfo.environment
        guard env["MW_VISIBLE_PROBE"] == "1" else {
            throw XCTSkip("Shows a window on the main screen: runs only with MW_VISIBLE_PROBE=1.")
        }
        let out = env["MW_VISIBLE_PROBE_OUT"] ?? NSTemporaryDirectory()
        let label = "\(env["MW_VISIBLE_PROBE_LABEL"] ?? "build")-\(kase.rawValue)-N\(count)"
        unsetenv("MW_VISIBLE_PROBE_ANSWERS")

        // An on-disk store, as the app has, removed afterwards.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("metawhisp-visible-probe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let container = try ModelContainer(for: ChatMessage.self,
                                           configurations: ModelConfiguration(url: folder.appendingPathComponent("chat.store")))
        try Self.seed(container, count: count)

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 450, height: 900),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "MetaChat visible probe — \(label)"
        if let screen = NSScreen.main?.visibleFrame {
            window.setFrameOrigin(NSPoint(x: screen.midX - window.frame.width / 2,
                                          y: max(screen.minY, screen.maxY - window.frame.height)))
        }
        let host = NSHostingView(rootView: ChatView().modelContainer(container))
        window.contentView = host

        let memoryBefore = Self.footprintMB()
        let watch = StallWatchdog(label: label, out: out, memoryBefore: memoryBefore)
        watch.begin()
        app.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        spin(3)

        var notes: [String] = ["key=\(window.isKeyWindow)", "visible=\(window.isVisible)",
                               "screen=\(window.screen.map { "\(Int($0.frame.width))x\(Int($0.frame.height))" } ?? "none")",
                               "document=\(Int(documentHeight(host)))pt"]
        switch kase {
        case .appear:
            spin(3)
        case .send:
            notes += try send(answered: true, container: container, host: host)
        case .refusedSend:
            notes += try send(answered: false, container: container, host: host)
        case .showEarlier:
            notes += showEarlier(times: 4, host: host, window: window)
        case .earlierThenSend:
            notes += showEarlier(times: 4, host: host, window: window)
            notes += try send(answered: true, container: container, host: host)
        case .wheel:
            notes += wheel(host: host)
        }
        spin(3)

        let memoryAfter = Self.footprintMB()
        watch.end()
        window.orderOut(nil)
        window.close()

        let line = watch.resultLine(memoryAfter: memoryAfter, notes: notes)
        print(line)
        StallWatchdog.append(line, to: out)
        XCTAssertLessThan(watch.longestStall, 5,
                          "the main thread stalled \(String(format: "%.1f", watch.longestStall)) s — \(line)")
    }

    // MARK: - What a case does

    /// A send through MetaChat's own submit(): the typing row shows. Answered: the message is saved after 0.3 s and
    /// a reply 2 s later, as ChatService saves them; refused: the send ends as one with no app behind it.
    private func send(answered: Bool, container: ModelContainer, host: NSView) throws -> [String] {
        final class HandOver: @unchecked Sendable {
            var received = false
            var unreadable = false
        }
        let handOver = HandOver()
        let observer = NotificationCenter.default.addObserver(forName: Notification.Name("MetaWhisp.visibleProbeSend"),
                                                              object: nil, queue: nil) { note in
            handOver.received = true
            guard let text = note.object as? String, let done = note.userInfo?["answered"] as? () -> Void else {
                handOver.unreadable = true
                return
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300_000_000)
                let writer = ModelContext(container)
                writer.insert(ChatMessage(sender: "human", text: text))
                try? writer.save()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                writer.insert(ChatMessage(sender: "ai", text: Self.longAnswer(0)))
                try? writer.save()
                done()
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        if answered { setenv("MW_VISIBLE_PROBE_ANSWERS", "1", 1) } else { unsetenv("MW_VISIBLE_PROBE_ANSWERS") }
        defer { unsetenv("MW_VISIBLE_PROBE_ANSWERS") }

        let before = documentHeight(host)
        NotificationCenter.default.post(name: .proactivePrefillChat, object: Self.question)
        spin(answered ? 6 : 4)
        let saved = (try? ModelContext(container).fetchCount(FetchDescriptor<ChatMessage>())) ?? -1
        return ["answered=\(answered ? (handOver.received ? (handOver.unreadable ? "unreadable" : "yes") : "no") : "refused")",
                "saved=\(saved)", "documentBeforeSend=\(Int(before))pt", "documentAfterSend=\(Int(documentHeight(host)))pt"]
    }

    /// Presses "Show earlier messages" `times` times: through accessibility, or a click on it at the top of the list
    /// when accessibility does not offer it. The list's height after each press shows whether it took.
    private func showEarlier(times: Int, host: NSView, window: NSWindow) -> [String] {
        var presses: [String] = []
        for _ in 0..<times {
            let how: String
            if let button = Self.accessibilityElement(titled: "Show earlier messages", in: host) {
                how = button.accessibilityPerformPress() ? "ax" : "ax-refused"
            } else if let scroll = Self.scrollView(in: host), let document = scroll.documentView {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: document.isFlipped ? 0 : max(0, document.frame.height - scroll.contentView.bounds.height)))
                scroll.reflectScrolledClipView(scroll.contentView)
                spin(0.5)
                // The button is the list's first row: 16 pt of padding, then a 22 pt label, centred.
                let y: CGFloat = document.isFlipped ? 27 : document.frame.height - 27
                click(at: document.convert(NSPoint(x: document.bounds.midX, y: y), to: nil), in: window)
                how = "click"
            } else {
                how = "none"
            }
            spin(1.5)
            presses.append("\(how):\(Int(documentHeight(host)))pt")
        }
        return ["showEarlier=" + presses.joined(separator: ",")]
    }

    /// Scroll-wheel gestures up through the list and back down, sent to the list's scroll view.
    private func wheel(host: NSView) -> [String] {
        guard let scroll = Self.scrollView(in: host) else { return ["wheel=no-scroll-view"] }
        let start = scroll.contentView.bounds.minY
        var top = start
        for (i, delta) in (Array(repeating: 160, count: 60) + Array(repeating: -160, count: 60)).enumerated() {
            let phase: CGScrollPhase = (i % 60 == 0) ? .began : (i % 60 == 59 ? .ended : .changed)
            guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: Int32(delta),
                                   wheel2: 0, wheel3: 0) else { continue }
            cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
            cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            if let event = NSEvent(cgEvent: cg) { scroll.scrollWheel(with: event) }
            spin(0.016)
            if i == 59 { top = scroll.contentView.bounds.minY }
        }
        spin(1)
        return ["wheel=\(Int(start))->\(Int(top))->\(Int(scroll.contentView.bounds.minY))pt"]
    }

    // MARK: - Helpers

    /// Runs the main run loop for `seconds`, in short turns, so the window's display cycle runs.
    private func spin(_ seconds: Double) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            RunLoop.main.run(until: min(end, Date().addingTimeInterval(0.01)))
        }
    }

    private func click(at point: NSPoint, in window: NSWindow) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                              clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) {
                window.sendEvent(event)
            }
            spin(0.05)
        }
    }

    private func documentHeight(_ host: NSView) -> CGFloat {
        Self.scrollView(in: host)?.documentView?.frame.height ?? -1
    }

    static func scrollView(in view: NSView) -> NSScrollView? {
        for sub in view.subviews {
            if let scroll = sub as? NSScrollView { return scroll }
            if let scroll = scrollView(in: sub) { return scroll }
        }
        return nil
    }

    static func accessibilityElement(titled title: String, in root: NSAccessibilityProtocol,
                                     depth: Int = 0) -> NSAccessibilityProtocol? {
        guard depth < 40 else { return nil }
        for child in root.accessibilityChildren() ?? [] {
            guard let element = child as? NSAccessibilityProtocol else { continue }
            if element.accessibilityLabel() == title || element.accessibilityTitle() == title { return element }
            if let found = accessibilityElement(titled: title, in: element, depth: depth + 1) { return found }
        }
        return nil
    }

    /// A history as a long-used MetaChat holds: short questions, questions with a screen card attached, short and
    /// long answers, lists.
    static func seed(_ container: ModelContainer, count: Int) throws {
        let context = ModelContext(container)
        let start = Date().addingTimeInterval(-Double(count) * 60)
        for i in 0..<count {
            let human = i % 2 == 0
            let message = ChatMessage(sender: human ? "human" : "ai", text: text(i))
            message.createdAt = start.addingTimeInterval(Double(i) * 60)
            context.insert(message)
        }
        try context.save()
    }

    static func text(_ i: Int) -> String {
        switch i % 12 {
        case 0: "Message \(i). What are my tasks for today?"
        case 1: "Message \(i). " + String(repeating: "The answer covers what was said in the meeting and what is still open. ", count: 6)
        case 2: "Message \(i). Screen card:\n" + String(repeating: "A paragraph of the page the question was asked about, with its numbers and names. ", count: 30)
            + "\n\nWhat does this page say about the deadline?"
        case 3: "Message \(i). Here is the list:\n" + (1...8).map { "- Point \($0): the review moved the date by a week." }.joined(separator: "\n")
        case 5: longAnswer(i)
        case 7: "Message \(i). Done."
        default: "Message \(i). " + (human(i) ? "And what about the follow-up?" : "Yes, it was agreed on Tuesday.")
        }
    }

    static func human(_ i: Int) -> Bool { i % 2 == 0 }

    static func longAnswer(_ i: Int) -> String {
        "Message \(i). **Summary**\n\n" + (1...6).map { section in
            "### Part \(section)\n" + String(repeating: "What was decided, who owns it and when it is due, with the reasons given. ", count: 4)
        }.joined(separator: "\n\n")
    }

    nonisolated static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }
}

/// Pings the main queue every 100 ms from its own thread and keeps the longest wait. A wait over 5 s takes a sample
/// of this process while the main thread is stuck; a case still running 60 s after it began writes its line and
/// ends the process, so a hang never holds the run.
final class StallWatchdog: @unchecked Sendable {
    static let sampleAfter: TimeInterval = 5
    static let cap: TimeInterval = 60

    private let lock = NSLock()
    private let label: String
    private let out: String
    private let memoryBefore: Double
    private var began: TimeInterval = 0
    private var running = false
    private var pingSent: TimeInterval?
    private var longest: TimeInterval = 0
    private var sampled = false

    init(label: String, out: String, memoryBefore: Double) {
        self.label = label
        self.out = out
        self.memoryBefore = memoryBefore
    }

    var samplePath: String { (out as NSString).appendingPathComponent("visible-hang-\(label).txt") }
    var longestStall: TimeInterval { lock.withLock { longest } }

    func begin() {
        lock.withLock {
            began = ProcessInfo.processInfo.systemUptime
            running = true
        }
        let thread = Thread { [self] in
            while tick() { usleep(100_000) }
        }
        thread.name = "ChatVisibleHangProbe.watchdog"
        thread.start()
    }

    func end() {
        lock.withLock { running = false }
    }

    /// One look at the main queue; false once the case is over.
    private func tick() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        guard running else {
            lock.unlock()
            return false
        }
        var takeSample = false
        if let sent = pingSent {
            longest = max(longest, now - sent)
            if now - sent > Self.sampleAfter, !sampled {
                sampled = true
                takeSample = true
            }
        } else {
            pingSent = now
            DispatchQueue.main.async { [self] in pong(sentAt: now) }
        }
        let overCap = now - began > Self.cap
        lock.unlock()

        if takeSample {
            let sample = Process()
            sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
            sample.arguments = ["\(getpid())", "3", "-file", samplePath]
            sample.standardOutput = FileHandle.nullDevice
            sample.standardError = FileHandle.nullDevice
            try? sample.run()
            sample.waitUntilExit()
        }
        if overCap {
            let stuck = lock.withLock { pingSent.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0 }
            let line = resultLine(memoryAfter: ChatVisibleHangProbe.footprintMB(),
                                  notes: [String(format: "HARD-CAP: still running %.0f s after it began, main thread stuck %.1f s",
                                                 Self.cap, stuck)])
            print(line)
            Self.append(line, to: out)
            fflush(stdout)
            exit(3)
        }
        return true
    }

    private func pong(sentAt: TimeInterval) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.withLock {
            longest = max(longest, now - sentAt)
            pingSent = nil
        }
    }

    func resultLine(memoryAfter: Double, notes: [String]) -> String {
        let (stall, wasSampled) = lock.withLock { (longest, sampled) }
        var parts = [String(format: "VISIBLE-PROBE %@ longestStallMs=%.0f", label, stall * 1000)]
        if wasSampled, let counts = Self.mainThreadCounts(inSampleAt: samplePath) {
            parts.append("sample=\(samplePath) mainSamples=\(counts.main) flushTransactions=\(counts.flush) "
                         + "updatePrefetchPhases=\(counts.prefetch) animation=\(counts.animation)")
        } else {
            parts.append(wasSampled ? "sample=unreadable" : "sample=none")
        }
        parts.append(String(format: "footprintMB=%.0f->%.0f", memoryBefore, memoryAfter))
        return (parts + notes).joined(separator: " ")
    }

    static func append(_ line: String, to folder: String) {
        let path = (folder as NSString).appendingPathComponent("visible-probe-results.txt")
        let data = Data((line + "\n").utf8)
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            handle.closeFile()
        } else {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }

    /// Main-thread samples in a `sample` report, and how many of them were inside each frame (a frame nested in
    /// itself counted once).
    static func mainThreadCounts(inSampleAt path: String)
        -> (main: Int, flush: Int, prefetch: Int, animation: Int)? {
        guard let report = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let lines = report.components(separatedBy: "\n")
        // The main thread's header names its queue when it stayed on one, "Main Thread" otherwise.
        guard let first = lines.firstIndex(where: { $0.contains("com.apple.main-thread") || $0.contains(": Main Thread") })
        else { return nil }
        func leading(_ line: String) -> (column: Int, count: Int)? {
            let chars = Array(line)
            guard let column = chars.firstIndex(where: \.isNumber) else { return nil }
            guard chars[..<column].allSatisfy({ " +!:|".contains($0) }) else { return nil }
            return (column, Int(String(chars[column...].prefix(while: \.isNumber))) ?? 0)
        }
        var thread: [String] = []
        for line in lines[(first + 1)...] {
            if line.trimmingCharacters(in: .whitespaces).isEmpty
                || line.range(of: #"^\s{4}\d+ Thread_"#, options: .regularExpression) != nil { break }
            thread.append(line)
        }
        func total(_ frame: String) -> Int {
            var sum = 0
            var inside: Int?
            for line in thread {
                guard let (column, count) = leading(line) else { continue }
                if let open = inside, column <= open { inside = nil }
                if inside == nil, line.contains(frame) {
                    sum += count
                    inside = column
                }
            }
            return sum
        }
        return (leading(lines[first])?.count ?? 0, total("GraphHost.flushTransactions()"),
                total("LazyLayoutViewCache.updatePrefetchPhases()"), total("AnimatorState"))
    }
}
