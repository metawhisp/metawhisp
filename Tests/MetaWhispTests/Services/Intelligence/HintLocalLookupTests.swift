import XCTest
import SwiftData
@testable import MetaWhisp

/// What this Mac already holds about the window the user is in.
///
/// A hint used to buy its context: a relevance gate call, then up to five
/// paid rounds of tool calls through the user's own history. The same tasks,
/// notes and earlier screens are on this Mac; this lookup reads them by the
/// window's own words, with no model and no network, and hands the one model
/// call a small bounded pack.
@MainActor
final class HintLocalLookupTests: XCTestCase {

    private var container: ModelContainer!
    private var context: ModelContext!
    private let t0 = Date(timeIntervalSince1970: 1_796_641_200)

    override func setUp() async throws {
        let schema = Schema([ScreenContext.self, UserMemory.self, TaskItem.self])
        container = try ModelContainer(for: schema,
                                       configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        context = ModelContext(container)
    }

    // MARK: - helpers

    @discardableResult
    private func task(_ text: String, at offset: TimeInterval = 0,
                      dismissed: Bool = false, completed: Bool = false,
                      status: String = "committed") -> TaskItem {
        let t = TaskItem(taskDescription: text, status: status)
        t.createdAt = t0.addingTimeInterval(offset)
        t.isDismissed = dismissed
        t.completed = completed
        context.insert(t)
        return t
    }

    @discardableResult
    private func memory(_ text: String, at offset: TimeInterval = 0, stated: Bool = false,
                        dismissed: Bool = false, needsReview: Bool = false) -> UserMemory {
        let m = UserMemory(content: text, category: stated ? "user" : "work",
                           sourceApp: "Test", confidence: 0.9)
        m.createdAt = t0.addingTimeInterval(offset)
        m.isDismissed = dismissed
        m.needsReview = needsReview
        context.insert(m)
        return m
    }

    @discardableResult
    private func screen(_ app: String, _ title: String, _ ocr: String,
                        at offset: TimeInterval = 0) -> ScreenContext {
        let s = ScreenContext(appName: app, windowTitle: title, ocrText: ocr)
        s.timestamp = t0.addingTimeInterval(offset)
        context.insert(s)
        return s
    }

    private func lookup(app: String = "Google Chrome", title: String? = "Q4 Budget review - Google Sheets",
                        visitStartedAt: Date? = nil) throws -> InsightContextPack {
        try context.save()
        return HintLocalLookup.lookup(in: context, appName: app, windowTitle: title,
                                      visitStartedAt: visitStartedAt ?? t0)
    }

    // MARK: - query

    func testTheQueryIsTheWindowsWordsAndTheAppName() {
        let tokens = HintLocalLookup.queryTokens(appName: "Google Chrome",
                                                 windowTitle: "Q4 Budget review — Google Sheets")
        XCTAssertEqual(tokens, ["budget", "review", "google", "sheets", "chrome"])
    }

    func testAnEmptyTitleQueriesTheAppNameOnly() {
        XCTAssertEqual(HintLocalLookup.queryTokens(appName: "Telegram", windowTitle: ""), ["telegram"])
        XCTAssertEqual(HintLocalLookup.queryTokens(appName: "Telegram", windowTitle: nil), ["telegram"])
    }

    /// No words to match means nothing found, never "some recent rows".
    func testNoWordsFindNothing() throws {
        task("Send the budget to Sam")
        memory("Sam owns the budget")
        screen("Notes", "Budget", "numbers")
        XCTAssertEqual(HintLocalLookup.queryTokens(appName: "", windowTitle: "— ·"), [])
        XCTAssertTrue(try lookup(app: "", title: "— ·").isEmpty)
    }

    // MARK: - matching

    func testAMatchingTaskIsFoundAndAnUnrelatedOneIsNot() throws {
        task("Send the Q4 budget to Sam")
        task("Book the dentist")
        let pack = try lookup()
        XCTAssertEqual(pack.tasks.map(\.text), ["Send the Q4 budget to Sam"])
        XCTAssertTrue(pack.tasks[0].id.hasPrefix("t-"))
    }

    func testMoreMatchingWordsComeFirstThenNewest() throws {
        task("Budget notes", at: 30)
        task("Review the budget sheets", at: 10)      // 3 words
        task("Budget for travel", at: 20)
        let pack = try lookup()
        XCTAssertEqual(pack.tasks.map(\.text),
                       ["Review the budget sheets", "Budget notes", "Budget for travel"])
    }

    func testMemoriesMatchOnHeadlineAndContentAndKeepTheirProvenance() throws {
        memory("The Q4 budget is due Friday", stated: true)
        let m = memory("Finance team owner")
        m.headline = "Budget owner is Sam"
        memory("Likes cycling")
        let pack = try lookup()
        XCTAssertEqual(pack.stated.map(\.text), ["The Q4 budget is due Friday"])
        XCTAssertEqual(pack.inferred.count, 1)
        XCTAssertTrue(pack.inferred[0].text.contains("Budget owner is Sam"))
    }

    func testDismissedCompletedStagedAndUnreviewedRowsStayOut() throws {
        task("Budget dismissed", dismissed: true)
        task("Budget done", completed: true)
        task("Budget staged", status: "staged")
        memory("Budget dismissed memory", dismissed: true)
        memory("Budget unreviewed memory", needsReview: true)
        XCTAssertTrue(try lookup().isEmpty)
    }

    // MARK: - past screens

    /// The screens of the visit the hint is about are "before this visit
    /// started" — the timestamp, not a set of ids, says so.
    func testAnEarlierScreenOfTheSameWindowIsALineWithItsOwnID() throws {
        let earlier = screen("Google Chrome", "Q4 Budget review - Google Sheets",
                             String(repeating: "Marketing 12,000 ", count: 40), at: -3600)
        _ = screen("Google Chrome", "Q4 Budget review - Google Sheets", "now", at: 0)
        screen("Mail", "Inbox", "unrelated", at: -100)
        let pack = try lookup(visitStartedAt: t0)
        XCTAssertEqual(pack.pastScreens.count, 1)
        XCTAssertEqual(pack.pastScreens[0].id, "s-\(earlier.id.uuidString.prefix(8))")
        XCTAssertLessThanOrEqual(pack.pastScreens[0].text.count, HintLocalLookup.maxPastScreenChars)
    }

    /// An earlier screen's line is clipped in unicode scalars: a title of one
    /// letter and thousands of combining marks is one Swift character.
    func testAnEarlierScreenWithCombiningMarksIsStillOneShortLine() throws {
        let marks = "Budget a" + String(repeating: "\u{0301}", count: 5_000)
        _ = screen("Google Chrome", marks, marks, at: -3600)
        let line = try XCTUnwrap(try lookup(visitStartedAt: t0).pastScreens.first,
                                 "clipped, the line fits the pack and stays in it")
        XCTAssertLessThanOrEqual(line.text.unicodeScalars.count, HintLocalLookup.maxPastScreenChars)
    }

    /// A long current visit used to fill the whole fetch bound with its own
    /// rows, so every earlier screen of the window was pushed out of the pack
    /// exactly when there was most of it to remember.
    func testALongCurrentVisitDoesNotPushTheEarlierScreensOut() throws {
        let earlier = screen("Google Chrome", "Q4 Budget review - Google Sheets",
                             "Marketing 12,000", at: -3600)
        var currentVisit: [ScreenContext] = []
        for i in 1...250 {
            currentVisit.append(screen("Google Chrome", "Q4 Budget review - Google Sheets",
                                       "now \(i)", at: Double(i)))
        }
        let pack = try lookup(visitStartedAt: t0)
        XCTAssertEqual(pack.pastScreens.map(\.id), ["s-\(earlier.id.uuidString.prefix(8))"])
        let currentIDs = Set(currentVisit.map { "s-\($0.id.uuidString.prefix(8))" })
        XCTAssertTrue(pack.pastScreens.allSatisfy { !currentIDs.contains($0.id) },
                      "a row stamped at or after the visit's start is the screen now")
    }

    // MARK: - bounds

    func testCapsPerKind() throws {
        for i in 0..<20 { task("Budget task \(i)", at: Double(i)) }
        for i in 0..<10 { memory("Budget stated \(i)", at: Double(i), stated: true) }
        for i in 0..<10 { memory("Budget inferred \(i)", at: Double(i)) }
        for i in 0..<20 { screen("Google Chrome", "Budget \(i)", "x", at: Double(-100 - i)) }
        let pack = try lookup()
        XCTAssertEqual(pack.tasks.count, 15)
        XCTAssertEqual(pack.stated.count + pack.inferred.count, 15, "15 memories, both kinds together")
        XCTAssertEqual(pack.pastScreens.count, 12)
    }

    func testTheWholePackStaysWithinFourThousandCharacters() throws {
        let long = String(repeating: "budget ", count: 60)
        for i in 0..<15 { task(long + "\(i)", at: Double(i)) }
        for i in 0..<15 { memory(long + "\(i)", at: Double(i)) }
        for i in 0..<12 { screen("Google Chrome", "Budget", long, at: Double(-100 - i)) }
        let pack = try lookup()
        let chars = (pack.tasks + pack.stated + pack.inferred + pack.pastScreens)
            .reduce(0) { $0 + $1.text.count }
        XCTAssertLessThanOrEqual(chars, InsightContextPack.maxTotalChars)
        XCTAssertFalse(pack.tasks.isEmpty)
    }

    /// Only the newest 200 rows of a kind are read, so the lookup's cost does
    /// not grow with years of history.
    func testOnlyTheNewestRowsOfAKindAreRead() throws {
        task("Budget from long ago", at: -1_000_000)
        for i in 0..<HintLocalLookup.fetchBound { task("Unrelated \(i)", at: Double(i)) }
        XCTAssertTrue(try lookup().tasks.isEmpty)
    }

    // MARK: - no network

    func testTheLookupMakesNoNetworkRequest() throws {
        task("Send the Q4 budget to Sam")
        memory("Sam owns the budget")
        screen("Google Chrome", "Q4 Budget review - Google Sheets", "numbers", at: -3600)
        FailingTransport.requests = 0
        URLProtocol.registerClass(FailingTransport.self)
        defer { URLProtocol.unregisterClass(FailingTransport.self) }
        let pack = try lookup()
        XCTAssertFalse(pack.isEmpty)
        XCTAssertEqual(FailingTransport.requests, 0)
    }

    /// The positive control: the stand-in transport does see a request made
    /// through the URL loading system, so the zero above means something.
    func testTheFailingTransportSeesARequest() async {
        FailingTransport.requests = 0
        URLProtocol.registerClass(FailingTransport.self)
        defer { URLProtocol.unregisterClass(FailingTransport.self) }
        _ = try? await URLSession.shared.data(from: URL(string: "https://example.invalid/probe")!)
        XCTAssertGreaterThan(FailingTransport.requests, 0)
    }
}

/// Fails, and counts, any request made through the URL loading system.
private final class FailingTransport: URLProtocol {
    nonisolated(unsafe) static var requests = 0
    override class func canInit(with request: URLRequest) -> Bool { requests += 1; return true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}
