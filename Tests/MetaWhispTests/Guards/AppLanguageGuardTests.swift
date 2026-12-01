import XCTest

/// Owner, 2026-09-26: any user language works, and the app's code holds no Russian. Language is understood by the
/// model or by structure, never by word lists. On 2026-11-30 the computer agent was found with eleven new Cyrillic
/// lines in app code (word lists and a canned reply), and nothing failed. This scans the SOURCE: an app file may hold
/// at most the Cyrillic lines it held at 1.4.9. Cleaning those older lines is a separate decision of the owner; the
/// number only goes down.
final class AppLanguageGuardTests: XCTestCase {
    private var repoRoot: URL {
        // …/Tests/MetaWhispTests/Guards/AppLanguageGuardTests.swift → repo root
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// Cyrillic lines per app file at 1.4.9 (release/1.4.9 cce2d86), counted the same way as below.
    private static let allowed: [String: Int] = [
        "App/AppDelegate.swift": 21,
        "Models/AppSettings.swift": 5,
        "Models/Conversation.swift": 4,
        "Models/ProjectAlias.swift": 1,
        "Models/TaskItem.swift": 2,
        "Services/Audio/MeetingAudioSilenceCutter.swift": 2,
        "Services/Audio/MeetingRecorder.swift": 4,
        "Services/Export/ObsidianMarkdownRenderer.swift": 5,
        "Services/Export/ObsidianPath.swift": 4,
        "Services/Intelligence/AdviceService.swift": 3,
        "Services/Intelligence/ChatService.swift": 42,
        "Services/Intelligence/ChatToolExecutor.swift": 11,
        "Services/Intelligence/DailySummaryService.swift": 1,
        "Services/Intelligence/EmbeddingService.swift": 1,
        "Services/Intelligence/InsightAssistantService.swift": 3,
        "Services/Intelligence/InsightInvestigator.swift": 1,
        "Services/Intelligence/InsightReferent.swift": 5,
        "Services/Intelligence/MeetingRecapState.swift": 2,
        "Services/Intelligence/MeetingTranscriptSanitizer.swift": 42,
        "Services/Intelligence/MemoryExtractor.swift": 4,
        "Services/Intelligence/ProactiveContextService.swift": 2,
        "Services/Intelligence/ProjectAggregator.swift": 1,
        "Services/Intelligence/ProjectAliasNormalizer.swift": 1,
        "Services/Intelligence/RealtimeScreenReactor.swift": 12,
        "Services/Intelligence/ScreenAgentDirector.swift": 25,
        "Services/Intelligence/ScreenAgentSpatialClaimGuard.swift": 5,
        "Services/Intelligence/StructuredGenerator.swift": 14,
        "Services/Intelligence/TaskExtractionFilters.swift": 6,
        "Services/Intelligence/TaskFulfillment.swift": 3,
        "Services/Intelligence/TaskHygiene.swift": 1,
        "Services/Intelligence/TaskPrioritizationService.swift": 1,
        "Services/Intelligence/TaskPromotionService.swift": 2,
        "Services/LLM/ModelRegistry.swift": 2,
        "Services/License/LicenseService.swift": 1,
        "Services/Processing/BrandGlossary.swift": 7,
        "Services/Processing/CorrectionDictionary.swift": 14,
        "Services/Processing/TextProcessor.swift": 1,
        "Services/Screen/ScreenContextService.swift": 1,
        "Services/System/CalendarEndStopDecision.swift": 1,
        "Services/System/KeyboardLayoutMapper.swift": 9,
        "Services/System/NotificationService.swift": 2,
        "Services/System/ScreenRetention.swift": 1,
        "Services/System/SystemLayoutLexicon.swift": 2,
        "Services/System/TextInsertionService.swift": 1,
        "Services/System/TranscriptionCoordinator.swift": 30,
        "Services/Transcription/DeepgramMeetingTranscriber.swift": 2,
        "Services/Transcription/TranscriptionConfidenceGate.swift": 1,
        "Services/Transcription/TranscriptionLanguageResolver.swift": 4,
        "Services/Transcription/WhisperKitEngine.swift": 6,
        "Views/Components/PillVariants.swift": 2,
        "Views/Components/ShrekPillView.swift": 1,
        "Views/FloatingVoice/FloatingVoiceWindowController.swift": 1,
        "Views/MeetingRecap/MeetingRecapView.swift": 3,
        "Views/Notifications/MWNotificationStackController.swift": 1,
        "Views/Windows/DashboardView.swift": 1,
        "Views/Windows/MainWindowController.swift": 2,
    ]

    static func isCyrillic(_ scalar: Unicode.Scalar) -> Bool { (0x0400...0x04FF).contains(scalar.value) }

    static func cyrillicLines(in source: String) -> Int {
        source.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.unicodeScalars.contains(where: isCyrillic) }
            .count
    }

    func testNoAppFileGainsCyrillicLines() throws {
        var grown: [String] = []
        var scanned = 0
        for folder in ["App", "Models", "Services", "Views"] {
            let base = repoRoot.appendingPathComponent(folder)
            guard let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in files where file.pathExtension == "swift" {
                let path = String(file.path.dropFirst(repoRoot.path.count + 1))
                let count = Self.cyrillicLines(in: try String(contentsOf: file, encoding: .utf8))
                scanned += 1
                if count > Self.allowed[path, default: 0] { grown.append("\(path): \(count) > \(Self.allowed[path, default: 0])") }
            }
        }
        XCTAssertGreaterThan(scanned, 300, "the guard must read the app's source — path resolution broke")
        XCTAssertEqual(grown, [], "Cyrillic added to app code: understand language with the model or by structure")
    }

    func testTheCountSeesALineWithCyrillicOnce() {
        let line = String(String.UnicodeScalarView([Unicode.Scalar(0x0434)!, Unicode.Scalar(0x0430)!]))
        XCTAssertEqual(Self.cyrillicLines(in: "plain\n\(line) and \(line)\n// \(line)\nplain"), 2)
        XCTAssertEqual(Self.cyrillicLines(in: "café naïve 日本"), 0)
    }
}
