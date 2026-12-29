import Foundation

/// TASK-74 step 0 — where a dictation's time goes, one `[Timing]` line per step, joined by the dictation's id.
///
/// The coordinator marks its steps from the key press that stopped the recording (`KeyPress.at`, taken before the
/// press was queued to the main thread), or from the stop itself when no key stopped it. Each request to the server writes the timing of its
/// own URLSession task (upload, wait, download), the try it was, and the server's times from that same response.
/// Lines are joined by the dictation's id, the try and the server's request id, never by clock: a hedged dictation
/// has several tries in flight, and joining by time would give the winner another try's numbers. No line holds the
/// dictation's text, a key or a URL.
/// When the key whose callback is running was pressed: set by `HotkeyService` around each callback it delivers, so the
/// callback knows how long the press waited for the main thread. nil outside a key's callback.
enum KeyPress {
    @TaskLocal static var at: ContinuousClock.Instant?
}

struct DictationTrace: Sendable {
    let id: UUID
    /// What the marks count from: the key press, or the stop when no key stopped the recording.
    let start: ContinuousClock.Instant
    let from: String

    /// The dictation the running task belongs to; set around a dictation's transcription, read by its requests.
    @TaskLocal static var current: DictationTrace?

    /// Where the lines go: the log, or a test's list.
    nonisolated(unsafe) static var write: (String) -> Void = { NSLog("[Timing] %@", $0) }

    init(id: UUID = UUID(), stopped: ContinuousClock.Instant = .now, pressed: ContinuousClock.Instant? = KeyPress.at) {
        self.id = id
        start = pressed ?? stopped
        from = pressed == nil ? "stop" : "key"
    }

    var tag: String { String(id.uuidString.prefix(8)).lowercased() }

    func mark(_ step: String, _ detail: String = "") {
        Self.write(line(step, detail, at: .now))
    }

    /// Marks a step of the dictation the running task belongs to, if any.
    static func mark(_ step: String, _ detail: String = "") {
        current?.mark(step, detail)
    }

    func line(_ step: String, _ detail: String, at now: ContinuousClock.Instant) -> String {
        let ms = Int(((now - start) / .milliseconds(1)).rounded())
        return "d=\(tag) \(step) +\(ms)ms" + (detail.isEmpty ? "" : " \(detail)")
    }
}

/// The server's `Server-Timing` header: `license;dur=118, …, req;desc="<id>", colo;desc="HKG"`. Only names and values
/// made of letters, digits and `-_.:` are kept, so nothing in a header can shape a log line.
struct ServerTiming: Equatable {
    struct Duration: Equatable {
        let name: String
        let ms: Int
    }

    private(set) var durations: [Duration] = []
    private(set) var requestId: String?
    private(set) var colo: String?

    init(_ header: String?) {
        guard let header else { return }
        for entry in header.split(separator: ",") {
            let parts = entry.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let name = parts.first, Self.isPlain(name), parts.count == 2 else { continue }
            let param = parts[1]
            if param.hasPrefix("dur="), let ms = Int(param.dropFirst(4)), ms >= 0 {
                durations.append(Duration(name: name, ms: ms))
            } else if param.hasPrefix("desc=") {
                var value = String(param.dropFirst(5))
                if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 { value = String(value.dropFirst().dropLast()) }
                guard Self.isPlain(value) else { continue }
                if name == "req" { requestId = value } else if name == "colo" { colo = value }
            }
        }
    }

    private static func isPlain(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 64 && text.unicodeScalars.allSatisfy {
            ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || "-_.:".unicodeScalars.contains($0)
        }
    }
}

/// The timing of one URLSession task, read from that task's own metrics. As the task's delegate it only reads:
/// nothing about the request changes.
final class RequestTiming: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    /// Where one task's time went, in milliseconds; a time is nil when its phase did not finish or was skipped.
    struct Phases: Equatable {
        var reused: Bool
        var connectMs: Int?
        var uploadMs: Int?
        var waitMs: Int?
        var downloadMs: Int?
        var taskMs: Int
        var sentBytes: Int64
    }

    private let lock = NSLock()
    private var collected: Phases?

    var phases: Phases? { lock.withLock { collected } }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let phases = Self.phases(of: metrics)
        lock.withLock { collected = phases }
    }

    static func phases(of metrics: URLSessionTaskMetrics) -> Phases {
        func ms(_ from: Date?, _ to: Date?) -> Int? {
            guard let from, let to else { return nil }
            return Int((to.timeIntervalSince(from) * 1000).rounded())
        }
        let last = metrics.transactionMetrics.last
        return Phases(reused: last?.isReusedConnection == true,
                      connectMs: ms(last?.connectStartDate, last?.connectEndDate),
                      uploadMs: ms(last?.requestStartDate, last?.requestEndDate),
                      waitMs: ms(last?.requestEndDate, last?.responseStartDate),
                      downloadMs: ms(last?.responseStartDate, last?.responseEndDate),
                      taskMs: Int((metrics.taskInterval.duration * 1000).rounded()),
                      sentBytes: last?.countOfRequestBodyBytesSent ?? 0)
    }

    /// This task's line: the dictation, the route, the try (`2.1` = the second try's first send), its outcome, where
    /// its time went, and the server's own times from the same response. Never the URL, which carries the prompt.
    static func line(route: String, attempt: String, phases: Phases?, response: URLResponse?, error: Error?) -> String {
        let http = response as? HTTPURLResponse
        let status = http.map { String($0.statusCode) } ?? "error(\((error as? URLError)?.code.rawValue ?? -1))"
        var parts = ["d=\(DictationTrace.current?.tag ?? "-")", route, "try=\(attempt)", "status=\(status)"]
        let server = ServerTiming(http?.value(forHTTPHeaderField: "Server-Timing"))
        if let id = server.requestId { parts.append("req=\(id)") }
        if let phases {
            func show(_ value: Int?) -> String { value.map(String.init) ?? "-" }
            parts.append("conn=\(phases.reused ? "reused" : show(phases.connectMs)) up=\(show(phases.uploadMs)) "
                + "wait=\(show(phases.waitMs)) down=\(show(phases.downloadMs)) task=\(phases.taskMs) "
                + "sent=\(phases.sentBytes / 1024)KB")
        }
        if !server.durations.isEmpty {
            parts.append("server=" + server.durations.map { "\($0.name):\($0.ms)" }.joined(separator: ","))
        }
        if let colo = server.colo { parts.append("colo=\(colo)") }
        return parts.joined(separator: " ")
    }

    /// The try whose answer the dictation took (`attempt` from 0), named by the request id of that answer itself: two
    /// tries can both bring an answer before the other is cancelled, and their lines do not say which one was used.
    static func winnerLine(route: String, attempt: Int, response: URLResponse) -> String {
        let id = ServerTiming((response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Server-Timing")).requestId
        return "d=\(DictationTrace.current?.tag ?? "-") \(route) winner try=\(attempt + 1) req=\(id ?? "-")"
    }

    /// Sends `request` with this task's timing written as one line, on success and on failure alike.
    static func data(for request: URLRequest, session: URLSession, route: String,
                     attempt: String) async throws -> (Data, URLResponse) {
        let timing = RequestTiming()
        do {
            let answer = try await session.data(for: request, delegate: timing)
            DictationTrace.write(line(route: route, attempt: attempt, phases: timing.phases, response: answer.1, error: nil))
            return answer
        } catch {
            DictationTrace.write(line(route: route, attempt: attempt, phases: timing.phases, response: nil, error: error))
            throw error
        }
    }
}
