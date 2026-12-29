import Foundation

/// TASK-74 — a dictation's own connection to the server, apart from `URLSession.shared`.
///
/// Every feature that talks to the server shares `URLSession.shared`, so a dictation's audio rode one connection with
/// all of the background traffic, and its text cleanup rode the connection its transcription had just stalled on: on
/// 2026-12-20 the first try sat 12.8 s without an answer, a hedged try on a new connection answered in 2.9 s, and the
/// cleanup then waited 14.4 s on the stalled connection for a server that took 1.3 s.
///
/// A dictation's requests (the warm before it, its first try, its cleanup) are lent this connection. "Dictation" is
/// every recording the coordinator transcribes for the user to wait on, a MetaChat voice question included (both run
/// inside a `DictationTrace`); meetings and selected-text translation never use it. When a hedged try
/// on a new connection delivers instead, that connection becomes the dictation's (`adopt`): the cleanup and the next
/// dictation ride the connection that just worked, and the one it replaced is closed once nothing borrowed from it is
/// still running. Nothing here starts a request or decides that a connection failed; only a delivery moves it.
final class DictationConnection: @unchecked Sendable {
    static let shared = DictationConnection()

    /// One borrowing of the connection: the session to send on, and which connection it was.
    struct Lease {
        let session: URLSession
        fileprivate let generation: Int
    }

    private let lock = NSLock()
    private let make: () -> URLSession
    private let close: (URLSession) -> Void
    private var current: (session: URLSession, generation: Int)?
    private var lastGeneration = 0
    private var borrowers: [Int: Int] = [:]
    /// Connections replaced while something borrowed from them was still running, closed when the last one returns.
    private var replaced: [Int: URLSession] = [:]

    init(make: @escaping () -> URLSession = { URLSession(configuration: .ephemeral) },
         close: @escaping (URLSession) -> Void = { $0.finishTasksAndInvalidate() }) {
        self.make = make
        self.close = close
    }

    /// A new connection for a hedged try; it is the caller's until `adopt` takes it or the caller closes it.
    func fresh() -> URLSession { make() }

    /// Bookkeeping for one dictation's hedged tries; the connections it does not hand back are closed the way this
    /// connection closes its own.
    func hedges() -> HedgeConnections { HedgeConnections(close: close) }

    /// Lends the dictation's connection, opening it on first use. Every lease is returned with `release`.
    func borrow() -> Lease {
        lock.lock()
        defer { lock.unlock() }
        let now: (session: URLSession, generation: Int)
        if let current {
            now = current
        } else {
            lastGeneration += 1
            now = (make(), lastGeneration)
            current = now
        }
        borrowers[now.generation, default: 0] += 1
        return Lease(session: now.session, generation: now.generation)
    }

    func release(_ lease: Lease) {
        let closing: URLSession?
        lock.lock()
        let left = (borrowers[lease.generation] ?? 1) - 1
        borrowers[lease.generation] = left > 0 ? left : nil
        closing = left > 0 ? nil : replaced.removeValue(forKey: lease.generation)
        lock.unlock()
        if let closing { close(closing) }
    }

    /// Runs `body` on the dictation's connection and returns the lease however it ends.
    func with<T>(_ body: (URLSession) async throws -> T) async rethrows -> T {
        let lease = borrow()
        defer { release(lease) }
        return try await body(lease.session)
    }

    /// A hedged try's connection delivered the dictation that `lease` was lent for: it becomes the dictation's
    /// connection, and the one it replaces closes once nothing borrowed from it is running. Only the connection the
    /// lease came from is replaced: when another delivery replaced it meanwhile, nothing changes and false is
    /// returned, and `session` stays the caller's to close.
    @discardableResult
    func adopt(_ session: URLSession, replacing lease: Lease) -> Bool {
        let closing: URLSession?
        lock.lock()
        guard let old = current, old.generation == lease.generation else {
            lock.unlock()
            return false
        }
        lastGeneration += 1
        current = (session, lastGeneration)
        if borrowers[old.generation] == nil {
            closing = old.session
        } else {
            replaced[old.generation] = old.session
            closing = nil
        }
        lock.unlock()
        if let closing { close(closing) }
        return true
    }
}

/// TASK-74 — the new connections a dictation's hedged tries opened, by try. After the tries the one that delivered
/// becomes the dictation's connection (when the dictation has one) and every other is closed; a lost try's connection
/// carries nothing further.
final class HedgeConnections: @unchecked Sendable {
    private let lock = NSLock()
    private let close: (URLSession) -> Void
    private var opened: [Int: URLSession] = [:]

    init(close: @escaping (URLSession) -> Void = { $0.finishTasksAndInvalidate() }) {
        self.close = close
    }

    /// A new connection for try `attempt` (from 0; the first try rides the dictation's own connection).
    func open(for attempt: Int, _ make: () -> URLSession) -> URLSession {
        let session = make()
        lock.lock()
        opened[attempt] = session
        lock.unlock()
        return session
    }

    /// The tries are over: `winner` delivered, or none did (nil). The winner's new connection is handed to
    /// `connection` in place of the one `lease` came from; every other new connection is closed.
    func settle(winner: Int?, connection: DictationConnection?, lease: DictationConnection.Lease?) {
        lock.lock()
        let all = opened
        opened = [:]
        lock.unlock()
        for (attempt, session) in all {
            if attempt == winner, let connection, let lease, connection.adopt(session, replacing: lease) { continue }
            close(session)
        }
    }
}
