import Foundation
import XCTest
@testable import MetaWhisp

/// TASK-74 — a dictation rides its own connection, and the connection that delivers its transcription carries its
/// cleanup: on 2026-12-20 the cleanup waited 14.4 s on the connection the first try had stalled on.
final class DictationConnectionTests: XCTestCase {
    /// Sessions are real but never send; what was closed is recorded.
    private final class Closed: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [URLSession] = []
        func add(_ session: URLSession) { lock.lock(); list.append(session); lock.unlock() }
        var all: [URLSession] { lock.lock(); defer { lock.unlock() }; return list }
    }

    private func connection(_ closed: Closed) -> DictationConnection {
        DictationConnection(make: { URLSession(configuration: .ephemeral) }, close: closed.add)
    }

    func testEveryRequestOfADictationRidesTheSameConnectionUntilAnotherDelivers() {
        let closed = Closed()
        let c = connection(closed)
        let a = c.borrow(), b = c.borrow()
        XCTAssertTrue(a.session === b.session)
        XCTAssertFalse(a.session === URLSession.shared, "not the connection every other feature shares")
        c.release(a); c.release(b)
        XCTAssertTrue(c.borrow().session === a.session, "returning a lease keeps the connection open")
        XCTAssertTrue(closed.all.isEmpty)
    }

    func testTheConnectionThatDeliveredBecomesTheDictationsForItsCleanup() {
        let closed = Closed()
        let c = connection(closed)
        let first = c.borrow()
        let hedge = c.fresh()
        XCTAssertTrue(c.adopt(hedge, replacing: first))
        XCTAssertTrue(c.borrow().session === hedge, "the cleanup rides the connection that just worked")
    }

    func testTheReplacedConnectionClosesOnlyWhenNothingBorrowedFromItIsRunning() {
        let closed = Closed()
        let c = connection(closed)
        let firstTry = c.borrow(), warm = c.borrow()
        XCTAssertTrue(c.adopt(c.fresh(), replacing: firstTry))
        XCTAssertTrue(closed.all.isEmpty, "a request still running on it would be cut off")
        c.release(firstTry)
        XCTAssertTrue(closed.all.isEmpty)
        c.release(warm)
        XCTAssertEqual(closed.all.count, 1)
        XCTAssertTrue(closed.all.first === firstTry.session)
    }

    func testAReplacedConnectionWithNothingRunningClosesAtOnce() {
        let closed = Closed()
        let c = connection(closed)
        let lease = c.borrow()
        c.release(lease)
        XCTAssertTrue(c.adopt(c.fresh(), replacing: lease))
        XCTAssertEqual(closed.all.count, 1)
        XCTAssertTrue(closed.all.first === lease.session)
    }

    func testALateDeliveryDoesNotReplaceTheConnectionThatReplacedItsOwn() {
        let closed = Closed()
        let c = connection(closed)
        let lease = c.borrow()
        let winner = c.fresh(), late = c.fresh()
        XCTAssertTrue(c.adopt(winner, replacing: lease))
        XCTAssertFalse(c.adopt(late, replacing: lease), "an older dictation's delivery cannot undo a newer one")
        XCTAssertTrue(c.borrow().session === winner)
        XCTAssertFalse(closed.all.contains { $0 === winner })
    }

    func testAReleaseOfAnOldLeaseNeverClosesTheCurrentConnection() {
        let closed = Closed()
        let c = connection(closed)
        let lease = c.borrow()
        let winner = c.fresh()
        c.adopt(winner, replacing: lease)
        c.release(lease)
        c.release(lease)   // a second release of the same lease changes nothing
        XCTAssertFalse(closed.all.contains { $0 === winner })
        XCTAssertTrue(c.borrow().session === winner)
    }

    func testLeasesFromManyTasksAtOnceAllComeBack() async {
        let closed = Closed()
        let c = connection(closed)
        let first = c.borrow()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<200 { group.addTask { await c.with { _ in } } }
            group.addTask { c.adopt(c.fresh(), replacing: first) }
        }
        c.release(first)
        XCTAssertEqual(closed.all.count, 1, "the replaced connection closes once, after every lease came back")
    }

    // MARK: - After the tries

    func testWhenAHedgedTryDeliversItsConnectionIsKeptAndTheOthersClose() {
        let closed = Closed()
        let c = connection(closed)
        let lease = c.borrow()
        let hedges = HedgeConnections(close: closed.add)
        let second = hedges.open(for: 1) { c.fresh() }
        let third = hedges.open(for: 2) { c.fresh() }
        hedges.settle(winner: 1, connection: c, lease: lease)
        XCTAssertTrue(c.borrow().session === second)
        XCTAssertTrue(closed.all.contains { $0 === third })
        XCTAssertFalse(closed.all.contains { $0 === second })
    }

    func testWhenTheFirstTryDeliversItsConnectionStaysAndEveryNewOneCloses() {
        let closed = Closed()
        let c = connection(closed)
        let lease = c.borrow()
        let hedges = HedgeConnections(close: closed.add)
        let second = hedges.open(for: 1) { c.fresh() }
        hedges.settle(winner: 0, connection: c, lease: lease)
        XCTAssertTrue(c.borrow().session === lease.session)
        XCTAssertTrue(closed.all.contains { $0 === second })
    }

    func testWhenNoTryDeliversEveryNewConnectionClosesAndTheDictationsStays() {
        let closed = Closed()
        let c = connection(closed)
        let lease = c.borrow()
        let hedges = HedgeConnections(close: closed.add)
        let second = hedges.open(for: 1) { c.fresh() }
        let third = hedges.open(for: 2) { c.fresh() }
        hedges.settle(winner: nil, connection: c, lease: lease)
        XCTAssertEqual(Set(closed.all.map(ObjectIdentifier.init)), Set([second, third].map(ObjectIdentifier.init)))
        XCTAssertTrue(c.borrow().session === lease.session)
    }

    func testOutsideADictationTheWinningNewConnectionIsClosedToo() {
        let closed = Closed()
        let hedges = HedgeConnections(close: closed.add)
        let second = hedges.open(for: 1) { URLSession(configuration: .ephemeral) }
        hedges.settle(winner: 1, connection: nil, lease: nil)
        XCTAssertTrue(closed.all.contains { $0 === second }, "with no dictation connection nothing keeps it")
    }

    // MARK: - The cleanup's connection

    /// Answers every request with `status`, records what it saw; one class per connection so the test knows which
    /// connection carried a request.
    private class Stub: URLProtocol {
        class var status: Int { 200 }
        nonisolated(unsafe) static var seen: [String] = []
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Stub.seen.append(String(describing: type(of: self)))
            let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"text":"ok"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
    private final class DictationStub: Stub {}
    private final class WinnerStub: Stub {}
    private final class SharedStub: Stub { override class var status: Int { 599 } }

    private func session(_ stub: Stub.Type) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [stub]
        return URLSession(configuration: config)
    }

    private func cleanupRequest() -> URLRequest {
        var request = URLRequest(url: URL(string: "https://api.metawhisp.com/api/pro/process")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        return request
    }

    override func setUp() {
        super.setUp()
        Stub.seen = []
        URLProtocol.registerClass(SharedStub.self)   // the shared connection answers 599, never the real server
    }

    override func tearDown() {
        URLProtocol.unregisterClass(SharedStub.self)
        super.tearDown()
    }

    func testADictationsCleanupRidesTheDictationsConnection() async throws {
        let c = DictationConnection(make: { self.session(DictationStub.self) }, close: { $0.invalidateAndCancel() })
        let (_, response) = try await DictationTrace.$current.withValue(DictationTrace()) {
            try await TextProcessor.sendCleanup(cleanupRequest(), connection: c)
        }
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(Stub.seen, ["DictationStub"])
    }

    func testAfterAHedgedTryDeliveredTheCleanupRidesThatTrysConnection() async throws {
        let c = DictationConnection(make: { self.session(DictationStub.self) }, close: { $0.invalidateAndCancel() })
        let lease = c.borrow()
        let hedges = HedgeConnections(close: { $0.invalidateAndCancel() })
        _ = hedges.open(for: 1) { session(WinnerStub.self) }
        hedges.settle(winner: 1, connection: c, lease: lease)
        c.release(lease)
        _ = try await DictationTrace.$current.withValue(DictationTrace()) {
            try await TextProcessor.sendCleanup(cleanupRequest(), connection: c)
        }
        XCTAssertEqual(Stub.seen, ["WinnerStub"], "not the connection the first try stalled on")
    }

    func testACleanupOutsideADictationKeepsTheSharedConnection() async throws {
        let c = DictationConnection(make: { self.session(DictationStub.self) }, close: { $0.invalidateAndCancel() })
        let (_, response) = try await TextProcessor.sendCleanup(cleanupRequest(), connection: c)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 599)
        XCTAssertEqual(Stub.seen, ["SharedStub"])
    }

    // MARK: - A proxy dictation end to end (Codex review: the hand-off must be pinned in transcribeViaProxy itself)

    private final class FailingStub: Stub { override class var status: Int { 503 } }

    /// Never answers; ends only when its task is cancelled.
    private final class HangStub: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() { Stub.seen.append("HangStub") }
        override func stopLoading() {}
    }

    /// Hands out sessions in order and records what was closed.
    private final class Sessions: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [URLSession] = []
        private var closedList: [URLSession] = []
        private var kinds: [AnyClass]
        init(_ kinds: [AnyClass]) { self.kinds = kinds }
        func make() -> URLSession {
            lock.lock(); defer { lock.unlock() }
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [kinds.isEmpty ? FailingStub.self : kinds.removeFirst()]
            let session = URLSession(configuration: config)
            made.append(session)
            return session
        }
        func close(_ session: URLSession) {
            lock.lock(); closedList.append(session); lock.unlock()
            session.invalidateAndCancel()
        }
        var all: [URLSession] { lock.lock(); defer { lock.unlock() }; return made }
        var closed: [URLSession] { lock.lock(); defer { lock.unlock() }; return closedList }
    }

    private func engine(_ sessions: Sessions) -> (CloudWhisperEngine, DictationConnection) {
        let c = DictationConnection(make: sessions.make, close: sessions.close)
        var system = CloudWhisperEngine.System()
        system.connection = c
        system.refreshUsage = {}
        return (CloudWhisperEngine(system: system), c)
    }

    private let oneSecond = [Float](repeating: 0, count: 16_000)

    func testADictationWhoseHedgedTryDeliversHasItsCleanupRideThatTrysConnection() async throws {
        let sessions = Sessions([FailingStub.self, WinnerStub.self])
        let (engine, c) = engine(sessions)
        let samples = oneSecond
        let text = try await DictationTrace.$current.withValue(DictationTrace()) { () async throws -> String in
            let result = try await engine.transcribeViaProxy(audioSamples: samples, language: nil, promptWords: [],
                                                             licenseKey: "test-license-a", countUsage: true)
            _ = try await TextProcessor.sendCleanup(cleanupRequest(), connection: c)
            return result.text
        }
        XCTAssertEqual(text, "ok")
        XCTAssertEqual(Stub.seen, ["FailingStub", "WinnerStub", "WinnerStub"],
                       "try 1 on the dictation's connection, try 2 on a new one, the cleanup on try 2's")
        XCTAssertEqual(sessions.all.count, 2)
        XCTAssertTrue(c.borrow().session === sessions.all[1], "the next dictation rides the connection that worked")
        XCTAssertEqual(sessions.closed.count, 1)
        XCTAssertTrue(sessions.closed.first === sessions.all[0], "the connection try 1 failed on is closed")
    }

    func testADictationNoTryDeliversClosesEveryNewConnectionAndKeepsItsOwn() async throws {
        let sessions = Sessions([FailingStub.self, FailingStub.self, FailingStub.self])
        let (engine, c) = engine(sessions)
        let samples = oneSecond
        do {
            _ = try await DictationTrace.$current.withValue(DictationTrace()) {
                try await engine.transcribeViaProxy(audioSamples: samples, language: nil, promptWords: [],
                                                    licenseKey: "test-license-a", countUsage: true)
            }
            XCTFail("every try failed, so the dictation fails")
        } catch {}
        XCTAssertEqual(Stub.seen, ["FailingStub", "FailingStub", "FailingStub"])
        XCTAssertEqual(sessions.all.count, 3)
        XCTAssertEqual(Set(sessions.closed.map(ObjectIdentifier.init)), Set(sessions.all[1...].map(ObjectIdentifier.init)))
        XCTAssertTrue(c.borrow().session === sessions.all[0], "a failure moves nothing")
    }

    func testACancelledDictationClosesItsHedgedConnectionAndKeepsItsOwn() async throws {
        let sessions = Sessions([HangStub.self, HangStub.self])
        let (engine, c) = engine(sessions)
        let samples = oneSecond
        let dictation = Task {
            try await DictationTrace.$current.withValue(DictationTrace()) {
                try await engine.transcribeViaProxy(audioSamples: samples, language: nil, promptWords: [],
                                                    licenseKey: "test-license-a", countUsage: true)
            }
        }
        // Try 2 goes out after 3.1 s with no answer (hedgeDelays for 1 s of audio); cancel once both are waiting.
        for _ in 0..<100 where sessions.all.count < 2 { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(sessions.all.count, 2, "the hedged try went out")
        dictation.cancel()
        _ = try? await dictation.value
        XCTAssertEqual(sessions.closed.count, 1)
        XCTAssertTrue(sessions.closed.first === sessions.all[1], "the hedged try's connection is closed")
        XCTAssertTrue(c.borrow().session === sessions.all[0], "a cancel moves nothing")
    }
}
