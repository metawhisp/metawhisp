import XCTest
@testable import MetaWhisp

// TASK-74 step 4: every request is intercepted; no server or credentials are used.
final class CloudWarmTests: XCTestCase {
    func testProxySendsOnePostWithCurrentBearerTimeoutOnTheDictationsConnectionOffMainThread() async {
        let probe = WarmProbe()
        let engine = probe.engine()
        await engine.warmForDictation().value
        let calls = probe.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.request.url?.absoluteString, "https://api.metawhisp.com/api/pro/warm")
        XCTAssertEqual(calls.first?.request.httpMethod, "POST")
        XCTAssertEqual(calls.first?.request.value(forHTTPHeaderField: "Authorization"), "Bearer test-license-a")
        XCTAssertEqual(calls.first?.request.timeoutInterval, 2)
        XCTAssertNil(calls.first?.request.httpBody)
        XCTAssertTrue(calls.first?.dictationSession == true, "it opens the connection the dictation's first try rides")
        XCTAssertFalse(calls.first?.onMainThread == true)
        XCTAssertEqual(probe.usageReads, [true])
    }

    func testOwnKeyNoKeyAndPausedRoutesSendNothing() async {
        let own = (provider: CloudTranscriptionProvider.openai, key: "test-own-key")
        let empty = (provider: CloudTranscriptionProvider.groq, key: "")
        let routes = [
            CloudWhisperEngine.route(plan: .free, licenseKey: nil, paused: false, countUsage: true, ownKey: own),
            CloudWhisperEngine.route(plan: .full, licenseKey: nil, paused: false, countUsage: true, ownKey: empty),
            CloudWhisperEngine.route(plan: .full, licenseKey: "test-license-a", paused: true, countUsage: true, ownKey: own),
            CloudWhisperEngine.route(plan: .full, licenseKey: "test-license-a", paused: true, countUsage: true, ownKey: empty)
        ]
        for route in routes {
            let probe = WarmProbe(route: route)
            await probe.engine().warmForDictation().value
            XCTAssertTrue(probe.calls.isEmpty)
            XCTAssertEqual(probe.usageReads, [true])
        }
    }

    func testTheWarmWaitsAtMostItsDeadlineInAllEvenForAnAnswerStillArriving() async {
        XCTAssertEqual(CloudWhisperEngine.System().deadline, .seconds(2))
        let probe = WarmProbe(reply: .slow)
        let started = ContinuousClock.now
        await probe.engine(deadline: .milliseconds(100)).warmForDictation().value
        XCTAssertLessThan(started.duration(to: .now), .seconds(3), "the deadline cancels the request, the answer is not awaited")
        XCTAssertEqual(probe.calls.count, 1, "and it is not sent again")
    }

    func testSecondStartWithinThirtySecondsIsSkippedAndAtThirtySecondsSends() async {
        let probe = WarmProbe()
        let engine = probe.engine()
        await engine.warmForDictation().value
        probe.advance(29.999)
        await engine.warmForDictation().value
        XCTAssertEqual(probe.calls.count, 1)
        probe.advance(0.001)
        await engine.warmForDictation().value
        XCTAssertEqual(probe.calls.count, 2)
    }

    func testAnotherKeySendsImmediatelyAndSwitchingBackKeepsItsCooldown() async {
        let probe = WarmProbe()
        let engine = probe.engine()
        await engine.warmForDictation().value
        probe.setRoute(.proxy(licenseKey: "test-license-b"))
        await engine.warmForDictation().value
        probe.setRoute(.proxy(licenseKey: "test-license-a"))
        await engine.warmForDictation().value
        XCTAssertEqual(probe.calls.map { $0.request.value(forHTTPHeaderField: "Authorization") },
                       ["Bearer test-license-a", "Bearer test-license-b"])
    }

    func testConcurrentStartsReserveOnlyOneAttemptBeforeSending() async {
        let probe = WarmProbe()
        let engine = probe.engine()
        let tasks = (0..<20).map { _ in engine.warmForDictation() }
        for task in tasks { await task.value }
        XCTAssertEqual(probe.calls.count, 1)
    }

    func testCooldownCanBeSharedAcrossEngineInstances() async {
        let probe = WarmProbe()
        let throttle = CloudWhisperEngine.WarmThrottle()
        await probe.engine(throttle: throttle).warmForDictation().value
        await probe.engine(throttle: throttle).warmForDictation().value
        XCTAssertEqual(probe.calls.count, 1)
    }

    func testEveryHTTPOutcomeIsIgnoredWithoutRetryOrPauseMutation() async {
        let pause = CloudDictationPause.mark
        for status in [204, 401, 403, 429, 500, 503] {
            let probe = WarmProbe(reply: .status(status))
            let engine = probe.engine()
            await engine.warmForDictation().value
            await engine.warmForDictation().value
            XCTAssertEqual(probe.calls.count, 1, "HTTP \(status) must not retry or reset the cooldown")
            XCTAssertEqual(CloudDictationPause.mark, pause)
        }
    }

    func testTransportFailureAndTimeoutAreIgnoredWithoutRetryOrPauseMutation() async {
        let pause = CloudDictationPause.mark
        for code in [URLError.cannotFindHost, .notConnectedToInternet, .timedOut, .cancelled] {
            let probe = WarmProbe(reply: .failure(code))
            let engine = probe.engine()
            await engine.warmForDictation().value
            await engine.warmForDictation().value
            XCTAssertEqual(probe.calls.count, 1)
            XCTAssertEqual(CloudDictationPause.mark, pause)
        }
    }
}

// TASK-74 step 4: locked fake clock, route and transport, also used by coordinator tests.
final class WarmProbe: @unchecked Sendable {
    enum Reply { case status(Int), failure(URLError.Code), held, slow }
    struct Call {
        let request: URLRequest
        let dictationSession: Bool
        let onMainThread: Bool
    }
    private let lock = NSLock()
    private var route: CloudRoute
    private var instant: TimeInterval = 100
    private var recorded: [Call] = []
    private var reads: [Bool] = []
    private var continuation: CheckedContinuation<Void, Never>?
    private let reply: Reply
    let connection = DictationConnection()
    let sent = XCTestExpectation(description: "Warm request reached the fake transport")
    let finished = XCTestExpectation(description: "Fake transport finished")

    init(route: CloudRoute = .proxy(licenseKey: "test-license-a"), reply: Reply = .status(204)) {
        self.route = route
        self.reply = reply
    }

    var calls: [Call] { lock.withLock { recorded } }
    var usageReads: [Bool] { lock.withLock { reads } }
    func advance(_ seconds: TimeInterval) { lock.withLock { instant += seconds } }
    func setRoute(_ value: CloudRoute) { lock.withLock { route = value } }
    func release() { lock.withLock { continuation?.resume(); continuation = nil } }

    func engine(throttle: CloudWhisperEngine.WarmThrottle = .init(), deadline: Duration? = nil) -> CloudWhisperEngine {
        var system = CloudWhisperEngine.System()
        if let deadline { system.deadline = deadline }
        system.route = { [self] countUsage in
            lock.withLock { reads.append(countUsage); return route }
        }
        system.now = { [self] in lock.withLock { instant } }
        system.connection = connection
        system.send = { [self] request, session in
            let lease = connection.borrow()
            connection.release(lease)
            lock.withLock {
                recorded.append(Call(request: request, dictationSession: session === lease.session && session !== URLSession.shared,
                                     onMainThread: Thread.isMainThread))
            }
            defer { finished.fulfill() }
            if case .slow = reply {
                // An answer that keeps trickling in: only cancellation ends it early.
                sent.fulfill()
                try await Task.sleep(for: .seconds(10))
            }
            if case .held = reply {
                await withCheckedContinuation { waiter in
                    lock.withLock { continuation = waiter }
                    sent.fulfill()
                }
            } else {
                sent.fulfill()
            }
            if case .failure(let code) = reply { throw URLError(code) }
            let status: Int
            if case .status(let value) = reply { status = value } else { status = 204 }
            // Even a quota-shaped refusal must not touch CloudDictationPause.
            let data = Data(#"{"code":"dictation_limit","reset_at_ms":9999999999999}"#.utf8)
            return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        return CloudWhisperEngine(system: system, warmThrottle: throttle)
    }
}
