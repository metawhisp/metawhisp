import SwiftData
import XCTest
@testable import MetaWhisp

/// TASK-74 step 0 — where a dictation's time goes, in `[Timing]` lines joined by the dictation's id and each try's own
/// request id: the server's timing header is read into its parts, a request's line carries its try and its own
/// response's times, and no line holds the dictation's text, the key or the request's URL.
@MainActor
final class DictationTimingTests: XCTestCase {
    private static let header = #"license;dur=118, reserve;dur=281, body;dur=176, provider;dur=690, total;dur=1290, req;desc="6f1c2a9e-1b7d-4c55-9e0a-2f5d8c3b7a11", colo;desc="HKG""#

    // MARK: - The server's header

    func testServerTimingIsReadIntoItsParts() {
        let timing = ServerTiming(Self.header)
        XCTAssertEqual(timing.durations.map(\.name), ["license", "reserve", "body", "provider", "total"])
        XCTAssertEqual(timing.durations.map(\.ms), [118, 281, 176, 690, 1290])
        XCTAssertEqual(timing.requestId, "6f1c2a9e-1b7d-4c55-9e0a-2f5d8c3b7a11")
        XCTAssertEqual(timing.colo, "HKG")
    }

    func testAMissingOrBrokenHeaderGivesNothing() {
        for header in [nil, "", ";;,,", "license;dur=abc", "req;desc="] as [String?] {
            let timing = ServerTiming(header)
            XCTAssertTrue(timing.durations.isEmpty, "\(header ?? "nil")")
            XCTAssertNil(timing.requestId, "\(header ?? "nil")")
        }
    }

    func testAHeaderValueCannotWriteIntoTheLog() {
        let timing = ServerTiming(#"x y;dur=5, req;desc="abc\#ndef %@ ghi", colo;desc="H K G""#)
        XCTAssertEqual(timing.durations.count, 0, "a name with a space is no name")
        XCTAssertEqual(timing.requestId, nil, "a value with a line break or a format sign is dropped")
        XCTAssertNil(timing.colo)
    }

    // MARK: - A request's line

    func testARequestLineCarriesItsTryAndItsOwnServerTimesAndNoURL() throws {
        let url = try XCTUnwrap(URL(string: "https://api.metawhisp.com/api/pro/transcribe?language=en&prompt=Brevo%2C%20MailChimp"))
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Server-Timing": Self.header])
        let phases = RequestTiming.Phases(reused: true, connectMs: nil, uploadMs: 210, waitMs: 1400, downloadMs: 3,
                                          taskMs: 1620, sentBytes: 402_000)
        let trace = DictationTrace()
        let line = DictationTrace.$current.withValue(trace) {
            RequestTiming.line(route: "transcribe", attempt: "2.1", phases: phases, response: response, error: nil)
        }
        XCTAssertTrue(line.hasPrefix("d=\(trace.tag) transcribe try=2.1 status=200 req=6f1c2a9e-1b7d-4c55-9e0a-2f5d8c3b7a11"), line)
        XCTAssertTrue(line.contains("conn=reused up=210 wait=1400 down=3 task=1620 sent=392KB"), line)
        XCTAssertTrue(line.contains("server=license:118,reserve:281,body:176,provider:690,total:1290 colo=HKG"), line)
        for secret in ["metawhisp.com", "prompt", "Brevo", "language="] {
            XCTAssertFalse(line.contains(secret), "\(secret) in \(line)")
        }
    }

    /// Codex review P3 — a connection that failed or was cancelled while it was made has no times, and it was not reused.
    func testAConnectionWithNoTimesIsUnknownNotReused() {
        let phases = RequestTiming.Phases(reused: false, connectMs: nil, uploadMs: nil, waitMs: nil, downloadMs: nil,
                                          taskMs: 40, sentBytes: 0)
        let line = RequestTiming.line(route: "transcribe", attempt: "1.1", phases: phases, response: nil,
                                      error: URLError(.cannotFindHost))
        XCTAssertTrue(line.contains("conn=- up=- wait=- down=- task=40 sent=0KB"), line)
    }

    /// Codex review P2 — two tries can both bring 200 before the loser is cancelled: the dictation says which one it took,
    /// by that response's own request id.
    func testTheWinnerIsNamedByItsOwnResponse() throws {
        let url = try XCTUnwrap(URL(string: "https://api.metawhisp.com/api/pro/transcribe?prompt=x"))
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                      headerFields: ["Server-Timing": Self.header]))
        let trace = DictationTrace()
        let line = DictationTrace.$current.withValue(trace) {
            RequestTiming.winnerLine(route: "transcribe", attempt: 1, response: response)
        }
        XCTAssertEqual(line, "d=\(trace.tag) transcribe winner try=2 req=6f1c2a9e-1b7d-4c55-9e0a-2f5d8c3b7a11")
    }

    func testAFailedTryStillSaysWhichTryAndWhy() {
        let line = RequestTiming.line(route: "process", attempt: "1.1", phases: nil, response: nil,
                                      error: URLError(.timedOut))
        XCTAssertEqual(line, "d=- process try=1.1 status=error(-1001)")
    }

    // MARK: - A dictation's marks

    func testAMarkCountsFromTheStopWhenNoKeyWasPressed() {
        let now = ContinuousClock.now
        let trace = DictationTrace(stopped: now - .milliseconds(1500))
        XCTAssertEqual(trace.from, "stop")
        XCTAssertEqual(trace.line("send", "audio=12.0s", at: now), "d=\(trace.tag) send +1500ms audio=12.0s")
    }

    /// Codex review P2 — the clock starts at the key, not when its callback reached the coordinator: a busy main thread
    /// would otherwise hide its wait.
    func testAMarkCountsFromTheKeyPress() {
        let now = ContinuousClock.now
        let trace = DictationTrace(stopped: now - .milliseconds(200), pressed: now - .milliseconds(700))
        XCTAssertEqual(trace.from, "key")
        XCTAssertEqual(trace.line("stop", "", at: now - .milliseconds(200)), "d=\(trace.tag) stop +500ms")
    }

    func testAKeyCallbackKnowsWhenItsKeyWasPressed() async {
        let settings = AppSettings.shared
        let saved = (settings.hotkeyMode, settings.transcribeHotkeyEnabled)
        settings.hotkeyMode = "pushToTalk"
        settings.transcribeHotkeyEnabled = true
        defer { (settings.hotkeyMode, settings.transcribeHotkeyEnabled) = saved }
        let scheduler = ManualHotkeyScheduler()
        let service = HotkeyService(schedule: scheduler.schedule, clock: { scheduler.now })
        var seen: (pressed: ContinuousClock.Instant?, ran: ContinuousClock.Instant)?
        service.register(onToggle: {}, onPTTStart: {}, onPTTStop: { seen = (KeyPress.at, .now) },
                         onTranslateToggle: {}, onTranslateLongPress: {}, onVoiceQuestionStart: {}, onVoiceQuestionStop: {})
        defer { service.unregister() }
        service.handleDeviceFlags(0x10)
        scheduler.advance(by: 0.15)
        await service.waitForPendingCallbacks()
        let released = ContinuousClock.now
        service.handleDeviceFlags(0)
        await service.waitForPendingCallbacks()
        let pressed = try? XCTUnwrap(seen?.pressed)
        XCTAssertNotNil(pressed, "the release's time reached its callback")
        if let pressed, let ran = seen?.ran {
            XCTAssertGreaterThanOrEqual(pressed, released)
            XCTAssertLessThanOrEqual(pressed, ran)
        }
        XCTAssertNil(KeyPress.at, "outside a key's callback there is no key")
    }

    /// Final speed review, P2 — a release the main thread got late still counts from when the key went up: the time
    /// comes from the event, not from when its handler ran.
    func testAReleaseHandledLateCountsFromItsEventTime() async {
        let settings = AppSettings.shared
        let saved = (settings.hotkeyMode, settings.transcribeHotkeyEnabled)
        settings.hotkeyMode = "pushToTalk"
        settings.transcribeHotkeyEnabled = true
        defer { (settings.hotkeyMode, settings.transcribeHotkeyEnabled) = saved }
        let scheduler = ManualHotkeyScheduler()
        let service = HotkeyService(schedule: scheduler.schedule, clock: { scheduler.now })
        var pressed: ContinuousClock.Instant?
        service.register(onToggle: {}, onPTTStart: {}, onPTTStop: { pressed = KeyPress.at },
                         onTranslateToggle: {}, onTranslateLongPress: {}, onVoiceQuestionStart: {}, onVoiceQuestionStop: {})
        defer { service.unregister() }
        service.handleDeviceFlags(0x10)
        scheduler.advance(by: 0.15)
        await service.waitForPendingCallbacks()
        let wentUp = ContinuousClock.now - .milliseconds(500)
        service.handleDeviceFlags(0, at: wentUp)
        await service.waitForPendingCallbacks()
        XCTAssertEqual(pressed, wentUp)
    }

    func testAnEventTimeBecomesTheMomentItHappened() {
        let now = ContinuousClock.now
        XCTAssertEqual(HotkeyService.instant(ofEventAt: 99.5, uptime: 100, now: now), now - .milliseconds(500))
    }

    func testAnEventWithoutATimeCountsFromNow() {
        let now = ContinuousClock.now
        XCTAssertEqual(HotkeyService.instant(ofEventAt: 0, uptime: 100, now: now), now, "a synthetic event has no time")
        XCTAssertEqual(HotkeyService.instant(ofEventAt: 101, uptime: 100, now: now), now, "a time ahead of now is not one")
    }

    /// Codex review P3 — the cloud refuses on its limit and the engine in use transcribes it: the answer is marked.
    func testAnAnswerAfterTheCloudLimitIsStillMarked() throws {
        let lines = try dictate(engine: LimitThenAnswer(), pressed: nil)
        let steps = lines.compactMap { $0.split(separator: " ").dropFirst().first.map(String.init) }
        XCTAssertEqual(Array(steps.prefix(5)), ["stop", "speech", "send", "send", "answer"], "\(lines)")
    }

    func testADictationStartedByAKeyCountsFromIt() throws {
        let lines = try dictate(engine: SilenceFillingEngine(said: "Send the proposal today."),
                                pressed: ContinuousClock.now - .milliseconds(500))
        let stop = try XCTUnwrap(lines.first)
        let ms = Int(stop.split(separator: " ")[2].dropFirst().dropLast(2)) ?? -1
        XCTAssertGreaterThanOrEqual(ms, 500, stop)
        XCTAssertTrue(stop.contains("from=key"), stop)
    }

    /// One dictation through the coordinator, its timing lines collected.
    private func dictate(engine: any TranscriptionEngine, pressed: ContinuousClock.Instant?) throws -> [String] {
        var lines: [String] = []
        let saved = DictationTrace.write
        DictationTrace.write = { line in lines.append(line) }
        defer { DictationTrace.write = saved }
        let settings = AppSettings.shared
        let previous = (settings.transcriptionEngine, settings.autoSubmit)
        settings.transcriptionEngine = "cloud"
        settings.autoSubmit = true
        defer { (settings.transcriptionEngine, settings.autoSubmit) = previous }
        let dictation = TranscriptionCoordinator(recorder: FakeMicrophone(), whisperEngine: nil,
                                                 textInserter: TextInsertionService(),
                                                 soundService: SoundService(enabled: { false }), settings: settings,
                                                 voiceQuestions: VoiceQuestionState(), cloudEngine: engine,
                                                 openMicrophoneSettings: {}, proxyAvailable: { true })
        dictation.insert = { _ in .autoPasted }
        dictation.startPTT()
        if let pressed { KeyPress.$at.withValue(pressed) { dictation.stopPTT() } } else { dictation.stopPTT() }
        let deadline = Date().addingTimeInterval(5)
        while !lines.contains(where: { $0.contains(" pasted ") }), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        return lines
    }

    func testADictationWritesItsStepsInOrderAndNeverItsText() throws {
        var lines: [String] = []
        let saved = DictationTrace.write
        DictationTrace.write = { line in lines.append(line) }
        defer { DictationTrace.write = saved }
        let settings = AppSettings.shared
        let previous = (settings.transcriptionEngine, settings.autoSubmit)
        settings.transcriptionEngine = "cloud"
        settings.autoSubmit = true
        defer { (settings.transcriptionEngine, settings.autoSubmit) = previous }

        let said = "Send the proposal today."
        let dictation = TranscriptionCoordinator(recorder: FakeMicrophone(), whisperEngine: nil,
                                                 textInserter: TextInsertionService(),
                                                 soundService: SoundService(enabled: { false }), settings: settings,
                                                 voiceQuestions: VoiceQuestionState(),
                                                 cloudEngine: SilenceFillingEngine(said: said),
                                                 openMicrophoneSettings: {}, proxyAvailable: { true })
        dictation.historyService = HistoryService(container: try ModelContainer(
            for: Schema(versionedSchema: MetaWhispSchemaV10.self),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
        dictation.insert = { _ in .autoPasted }
        dictation.startPTT()
        dictation.stopPTT()
        let deadline = Date().addingTimeInterval(5)
        while dictation.stage != .idle || !lines.contains(where: { $0.contains(" kept ") }), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        let steps = lines.compactMap { $0.split(separator: " ").dropFirst().first.map(String.init) }
        XCTAssertEqual(steps, ["stop", "speech", "send", "answer", "text", "insert", "pasted", "kept"], "\(lines)")
        let ids = Set(lines.map { $0.split(separator: " ").first.map(String.init) ?? "" })
        XCTAssertEqual(ids.count, 1, "one dictation, one id: \(lines)")
        for word in ["Send", "proposal", "today"] {
            XCTAssertFalse(lines.contains { $0.contains(word) }, "\(word) in \(lines)")
        }
    }
}

/// Final speed review, P2: the `text` line says what came of the cleanup, so a dictation whose cleanup was refused
/// (the AI allowance used up) is told apart from one that was cleaned, and the speed median counts only the latter.
@MainActor
final class DictationTimingCleanupTests: XCTestCase {
    private final class Cleanup: TranscriptPostProcessor {
        enum Answer { case cleaned, unchanged, refused }
        let answer: Answer
        init(_ answer: Answer) { self.answer = answer }
        var needsProcessing: Bool { true }
        var wantsPlace: Bool { false }
        func process(_ text: String, translate: Bool, place: PlaceAddress?) async throws -> (String, Bool) {
            switch answer {
            case .cleaned: return ("Cleaned.", true)
            case .unchanged: return (text, false)
            case .refused: throw NSError(domain: "test", code: 429)
            }
        }
    }

    private func textLine(_ processor: (any TranscriptPostProcessor)?) throws -> String {
        var lines: [String] = []
        let saved = DictationTrace.write
        DictationTrace.write = { line in lines.append(line) }
        defer { DictationTrace.write = saved }
        let settings = AppSettings.shared
        let previous = (settings.transcriptionEngine, settings.autoSubmit)
        settings.transcriptionEngine = "cloud"
        settings.autoSubmit = true
        defer { (settings.transcriptionEngine, settings.autoSubmit) = previous }
        let dictation = TranscriptionCoordinator(recorder: FakeMicrophone(), whisperEngine: nil,
                                                 textInserter: TextInsertionService(),
                                                 soundService: SoundService(enabled: { false }), settings: settings,
                                                 voiceQuestions: VoiceQuestionState(),
                                                 cloudEngine: SilenceFillingEngine(said: "Send the proposal today."),
                                                 openMicrophoneSettings: {}, proxyAvailable: { true })
        dictation.textProcessor = processor
        dictation.insert = { _ in .autoPasted }
        dictation.startPTT()
        dictation.stopPTT()
        let deadline = Date().addingTimeInterval(5)
        while !lines.contains(where: { $0.contains(" pasted ") }), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return try XCTUnwrap(lines.first { $0.split(separator: " ").dropFirst().first == "text" }, "\(lines)")
    }

    func testARefusedCleanupIsWrittenAsFailed() throws {
        XCTAssertTrue(try textLine(Cleanup(.refused)).hasSuffix("processed=failed"))
    }

    func testACleanedTextIsWrittenAsDone() throws {
        XCTAssertTrue(try textLine(Cleanup(.cleaned)).hasSuffix("processed=done"))
    }

    func testACleanupThatLeftTheTextAsItWasIsWrittenAsSkipped() throws {
        XCTAssertTrue(try textLine(Cleanup(.unchanged)).hasSuffix("processed=skipped"))
    }

    func testADictationWithNoCleanupIsWrittenAsNo() throws {
        XCTAssertTrue(try textLine(nil).hasSuffix("processed=no"))
    }
}

/// Refuses its first recording on the cloud limit, as the cloud engine does when the account's dictation is used up,
/// and transcribes the next: the coordinator sends the recording again to the engine in use, here the same one.
private final class LimitThenAnswer: TranscriptionEngine, @unchecked Sendable {
    let name = "Limit then answer"
    let isModelLoaded = true
    private let lock = NSLock()
    private var calls = 0

    func loadModel(_ modelName: String, progressHandler: (@Sendable (Double) -> Void)?) async throws {}
    func unloadModel() async {}

    func transcribe(audioSamples: [Float], language: String?, promptWords: [String],
                    countUsage: Bool) async throws -> TranscriptionResult {
        let first = lock.withLock { () -> Bool in calls += 1; return calls == 1 }
        if first { throw TranscriptionError.cloudLimit(resetAt: Date().addingTimeInterval(3600)) }
        return TranscriptionResult(text: "Send the proposal today.", language: "en", duration: 1.3, processingTime: 0.1,
                                   segments: [])
    }
}
