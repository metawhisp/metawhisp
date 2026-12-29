import AppKit
import SwiftData
import XCTest
@testable import MetaWhisp

/// TASK-74 step 1 — a dictation is pasted first and kept in the history after: the save and its grouping no longer stand
/// between the text and the ⌘V. What the record keeps is the text pasted and the settings as they were before the
/// paste waited; a voice question still does neither, and with auto-paste off nothing touches the clipboard.
@MainActor
final class PasteBeforeHistoryTests: XCTestCase {
    private static let said = "Send the proposal today."
    private var saved: (engine: String, autoSubmit: Bool, model: String, translateTo: String) = ("", true, "", "")
    private var island = VoiceQuestionState()

    override func setUpWithError() throws {
        let settings = AppSettings.shared
        saved = (settings.transcriptionEngine, settings.autoSubmit, settings.selectedModel, settings.translateTo)
        settings.transcriptionEngine = "cloud"
        settings.autoSubmit = true
        island = VoiceQuestionState()
    }

    override func tearDownWithError() throws {
        island.dismiss()
        let settings = AppSettings.shared
        settings.transcriptionEngine = saved.engine
        settings.autoSubmit = saved.autoSubmit
        settings.selectedModel = saved.model
        settings.translateTo = saved.translateTo
    }

    /// A paste that holds until released, and remembers what it was given.
    @MainActor
    private final class HeldPaste {
        private(set) var texts: [String] = []
        private var waiting: CheckedContinuation<TextInsertionService.InsertOutcome, Never>?
        var holds = true
        var isHeld: Bool { waiting != nil }

        func paste(_ text: String) async -> TextInsertionService.InsertOutcome {
            texts.append(text)
            guard holds else { return .autoPasted }
            return await withCheckedContinuation { waiting = $0 }
        }

        func release(_ outcome: TextInsertionService.InsertOutcome = .autoPasted) {
            let continuation = waiting
            waiting = nil
            continuation?.resume(returning: outcome)
        }
    }

    private func history() throws -> HistoryService {
        HistoryService(container: try ModelContainer(for: Schema(versionedSchema: MetaWhispSchemaV10.self),
                                                     configurations: ModelConfiguration(isStoredInMemoryOnly: true)))
    }

    /// The records as a new context reads them from the store.
    private func records(in history: HistoryService) throws -> [HistoryItem] {
        try ModelContext(history.modelContainer).fetch(FetchDescriptor<HistoryItem>())
    }

    private func flow(_ microphone: FakeMicrophone, history: HistoryService?, paste: HeldPaste) -> TranscriptionCoordinator {
        let flow = TranscriptionCoordinator(recorder: microphone, whisperEngine: nil, textInserter: TextInsertionService(),
                                            soundService: SoundService(enabled: { false }), settings: AppSettings.shared,
                                            voiceQuestions: island, cloudEngine: SilenceFillingEngine(said: Self.said),
                                            openMicrophoneSettings: {}, proxyAvailable: { true })
        flow.historyService = history
        flow.insert = { text in await paste.paste(text) }
        return flow
    }

    private func spin(until done: () -> Bool, within seconds: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func testHistoryWaitsUntilThePasteIsSent() throws {
        let kept = try history()
        let paste = HeldPaste()
        let dictation = flow(FakeMicrophone(), history: kept, paste: paste)
        dictation.startPTT()
        dictation.stopPTT()
        spin(until: { paste.isHeld })
        XCTAssertEqual(paste.texts, [Self.said])
        XCTAssertEqual(try records(in: kept).count, 0, "nothing is saved while the paste waits")
        XCTAssertNotEqual(dictation.stage, .idle)
        paste.release()
        spin(until: { dictation.stage == .idle })
        XCTAssertEqual(try records(in: kept).map(\.displayText), [Self.said])
    }

    func testTheSavedRecordReadsAsThePastedText() throws {
        let kept = try history()
        let paste = HeldPaste()
        paste.holds = false
        let microphone = FakeMicrophone()
        let dictation = flow(microphone, history: kept, paste: paste)
        dictation.startPTT()
        dictation.stopPTT()
        spin(until: { dictation.stage == .idle })
        let record = try XCTUnwrap(try records(in: kept).first)
        XCTAssertEqual(record.displayText, paste.texts.first, "the Library shows what was pasted")
        XCTAssertEqual(record.modelName, AppSettings.shared.selectedModel)
        XCTAssertEqual(record.source, "microphone")
        XCTAssertNil(record.translatedTo)
        XCTAssertEqual(record.audioDuration, Double(microphone.recording.count) / 16_000, accuracy: 0.001)
    }

    func testSettingsChangedDuringThePasteDoNotReachTheRecord() throws {
        let kept = try history()
        let paste = HeldPaste()
        AppSettings.shared.selectedModel = "model-before"
        AppSettings.shared.translateTo = "de"
        let dictation = flow(FakeMicrophone(), history: kept, paste: paste)
        dictation.toggleWithTranslation()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        dictation.toggle()
        spin(until: { paste.isHeld })
        AppSettings.shared.selectedModel = "model-after"
        AppSettings.shared.translateTo = "fr"
        paste.release()
        spin(until: { dictation.stage == .idle })
        let record = try XCTUnwrap(try records(in: kept).first)
        XCTAssertEqual(record.modelName, "model-before")
        XCTAssertEqual(record.translatedTo, "de")
    }

    func testWithAutoPasteOffTheClipboardIsUntouchedAndTheHistoryIsSaved() throws {
        AppSettings.shared.autoSubmit = false
        let kept = try history()
        let paste = HeldPaste()
        let clipboard = NSPasteboard.general.changeCount
        let dictation = flow(FakeMicrophone(), history: kept, paste: paste)
        dictation.startPTT()
        dictation.stopPTT()
        spin(until: { dictation.stage == .idle })
        XCTAssertEqual(paste.texts, [], "no paste was asked for")
        XCTAssertEqual(NSPasteboard.general.changeCount, clipboard, "the clipboard was not touched")
        XCTAssertEqual(try records(in: kept).map(\.displayText), [Self.said])
    }

    func testAVoiceQuestionNeitherPastesNorSaves() throws {
        let kept = try history()
        let paste = HeldPaste()
        let dictation = flow(FakeMicrophone(), history: kept, paste: paste)
        dictation.startVoiceQuestion()
        dictation.stopVoiceQuestion()
        spin(until: { if case .error = self.island.phase { return true } else { return false } })
        spin(until: { dictation.stage == .idle })
        XCTAssertEqual(paste.texts, [])
        XCTAssertEqual(try records(in: kept).count, 0)
    }

    func testAToggleDuringThePasteIsIgnoredAsDuringProcessing() throws {
        let paste = HeldPaste()
        let microphone = FakeMicrophone()
        let dictation = flow(microphone, history: nil, paste: paste)
        dictation.startPTT()
        dictation.stopPTT()
        spin(until: { paste.isHeld })
        let sessions = microphone.captureSession
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        dictation.toggle()
        dictation.startPTT()
        XCTAssertEqual(microphone.captureSession, sessions, "no recording started while the paste waits")
        XCTAssertFalse(microphone.isRecording)
        paste.release()
        spin(until: { dictation.stage == .idle })
    }

    func testAPasteLeftOnTheClipboardSaysSoAndStillKeepsTheRecord() throws {
        let kept = try history()
        let paste = HeldPaste()
        let dictation = flow(FakeMicrophone(), history: kept, paste: paste)
        dictation.startPTT()
        dictation.stopPTT()
        spin(until: { paste.isHeld })
        paste.release(.clipboardOnly)
        spin(until: { dictation.stage == .idle })
        XCTAssertEqual(dictation.lastError, "Copied to clipboard — press ⌘V to paste")
        XCTAssertEqual(try records(in: kept).count, 1)
    }
}
