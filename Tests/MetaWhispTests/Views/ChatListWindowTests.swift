import AppKit
import SwiftData
import SwiftUI
import XCTest
@testable import MetaWhisp

/// TASK-63 — MetaChat's list is handed a window of the latest messages, never every message ever saved. On
/// 1.5.3 a lazy stack laid out the whole history (495 messages) after a send and kept the main thread busy for
/// minutes. The view is hosted in a borderless window that is never ordered in.
@MainActor
final class ChatListWindowTests: XCTestCase {

    // MARK: - The hosted list

    /// The list a 1,000-message history gets is as tall as the one a 100-message history gets: it is given the
    /// latest page, not 1,000 rows.
    func testALongHistoryGivesTheListOnlyItsLatestPage() throws {
        let page = try hosted(messages: 100)
        defer { page.window.close() }
        let long = try hosted(messages: 1000)
        defer { long.window.close() }

        let pageHeight = try XCTUnwrap(page.documentHeight)
        let longHeight = try XCTUnwrap(long.documentHeight)
        XCTAssertLessThan(longHeight, pageHeight * 1.5,
                          "a 1,000-message history laid out \(Int(longHeight)) pt against \(Int(pageHeight)) pt for 100")
        XCTAssertFalse(long.window.isVisible)
    }

    /// The list's height is known at its first layout: scrolling through every row, top to bottom, does not change
    /// it. A lazy stack only estimates the rows it has not laid out, and its height moves as they are laid out.
    func testTheListHeightIsExactBeforeAnyRowIsScrolledTo() throws {
        let host = try hosted(messages: ChatView.listPage)
        defer { host.window.close() }
        let scroll = try XCTUnwrap(host.scrollView)
        let first = try XCTUnwrap(host.documentHeight)

        for y in stride(from: 0, through: first, by: scroll.contentView.bounds.height / 2) {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(scroll.contentView)
            spin(host.view, seconds: 0.05)
        }
        let scrolled = try XCTUnwrap(host.documentHeight)
        XCTAssertEqual(scrolled, first, accuracy: 1,
                       "the list was \(Int(first)) pt tall at first layout and \(Int(scrolled)) pt once every row was shown")
    }

    /// A message saved while the user reads further up still lands at the bottom, in view, and the main thread
    /// is not held for long doing it.
    func testANewMessageLandsInViewAtTheBottomOfALongHistory() throws {
        let host = try hosted(messages: 1000)
        defer { host.window.close() }
        let scroll = try XCTUnwrap(host.scrollView)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        _ = spin(host.view, seconds: 0.5)

        let writer = ModelContext(host.container)
        writer.insert(Self.message(sender: "human", text: "One more question", at: Self.base.addingTimeInterval(5000)))
        try writer.save()
        let longestStep = spin(host.view, seconds: 1.5)

        // At the bottom: only the list's own 16 pt padding under the last message stays out of view.
        let document = try XCTUnwrap(scroll.documentView?.frame.height)
        XCTAssertLessThanOrEqual(document - scroll.contentView.bounds.maxY, 16 + 1,
                                 "the new message is not in view: \(Int(document - scroll.contentView.bounds.maxY)) pt below")
        XCTAssertLessThan(longestStep, 1.0, "the main thread was held \(longestStep) s")
    }

    // MARK: - How many it holds

    /// Once the history is cleared, the list holds one page again; while messages remain, the pages the user
    /// asked for stay.
    func testClearingTheHistoryShrinksTheListBackToOnePage() throws {
        let limit = ListLimit(ChatView.listPage * 3)
        let host = try hostedThread(messages: 250, limit: limit)
        defer { host.window.close() }

        let writer = ModelContext(host.container)
        writer.insert(Self.message(sender: "human", text: "One more question", at: Self.base.addingTimeInterval(5000)))
        try writer.save()
        spin(host.view, seconds: 1)
        XCTAssertEqual(limit.value, ChatView.listPage * 3, "a new message took away the pages asked for")

        // As ChatService.clearHistory clears it: every message, from its own context.
        let clearer = ModelContext(host.container)
        try clearer.delete(model: ChatMessage.self)
        try clearer.save()
        spin(host.view, seconds: 1)
        XCTAssertNil(host.scrollView, "the cleared history still shows a list")
        XCTAssertEqual(limit.value, ChatView.listPage, "the cleared history still holds \(limit.value) messages' room")
    }

    /// An errand card's Open in MetaChat, MetaChat already open, for a result older than the list holds: the list
    /// grows by the pages that reach it and shows it.
    func testOpenInMetaChatReachesAnOlderResultWhileMetaChatIsOpen() throws {
        let limit = ListLimit(ChatView.listPage)
        let host = try hostedThread(messages: 250, limit: limit)
        defer { host.window.close() }
        let result = try message(20, in: host.container)

        NotificationCenter.default.post(name: .metaChatShowMessage, object: result)
        spin(host.view, seconds: 1)

        XCTAssertEqual(limit.value, ChatView.listPage * 3, "the list did not grow to the result")
        try assertShowsMessage(20, of: 250, in: host)
    }

    /// The same, when the card's click opens MetaChat: the request waits for it and is served as it appears.
    func testOpenInMetaChatReachesAnOlderResultAsMetaChatOpens() throws {
        let container = try store(messages: 250)
        var request: UUID? = try message(20, in: container)
        let limit = ListLimit(ChatView.listPage)
        let host = host(Thread(limit: limit, takeShowRequest: { defer { request = nil }; return request })
                            .modelContainer(container), container: container)
        defer { host.window.close() }

        XCTAssertEqual(limit.value, ChatView.listPage * 3, "the list did not grow to the result")
        try assertShowsMessage(20, of: 250, in: host)
    }

    // MARK: - What the list is given

    /// A 1,000-message store gives the list 101 rows: the latest page, oldest at the top, and one that only says
    /// earlier messages exist.
    func testTheListIsGivenTheLatestPageOldestFirst() throws {
        let container = try store(messages: 1000)
        let fetched = try ModelContext(container).fetch(ChatView.listDescriptor(limit: ChatView.listPage))
        XCTAssertEqual(fetched.count, ChatView.listPage + 1)

        let window = ChatView.listWindow(fetched, limit: ChatView.listPage)
        XCTAssertEqual(window.messages.map(Self.index), Array(900..<1000))
        XCTAssertTrue(window.hasEarlier)
    }

    /// Each "Show earlier messages" adds a page above, until the very first message is reached.
    func testEarlierMessagesAreReachedAPageAtATime() throws {
        let container = try store(messages: 250)
        let context = ModelContext(container)
        func shown(_ limit: Int) throws -> (messages: [Int], hasEarlier: Bool) {
            let window = ChatView.listWindow(try context.fetch(ChatView.listDescriptor(limit: limit)), limit: limit)
            return (window.messages.map(Self.index), window.hasEarlier)
        }
        let second = try shown(ChatView.listPage * 2)
        XCTAssertEqual(second.messages, Array(50..<250))
        XCTAssertTrue(second.hasEarlier)
        let third = try shown(ChatView.listPage * 3)
        XCTAssertEqual(third.messages, Array(0..<250))
        XCTAssertFalse(third.hasEarlier, "nothing is left to show")
    }

    /// A new message is the last one the list shows; the oldest leaves the full page.
    func testANewMessageIsTheLastOneShown() throws {
        let container = try store(messages: 1000)
        let writer = ModelContext(container)
        writer.insert(Self.message(sender: "human", text: "One more question", at: Self.base.addingTimeInterval(1000)))
        try writer.save()

        let window = ChatView.listWindow(try ModelContext(container).fetch(ChatView.listDescriptor(limit: ChatView.listPage)),
                                         limit: ChatView.listPage)
        XCTAssertEqual(window.messages.count, ChatView.listPage)
        XCTAssertEqual(window.messages.last?.text, "One more question")
        XCTAssertEqual(window.messages.first.map(Self.index), 901)
    }

    /// The room the list needs to include a message: whole pages, up to and including it; a message saved in
    /// the same instant as others is reached with all of them; one that is not saved asks for nothing.
    func testTheListGrowsByWholePagesToReachAnOlderMessage() throws {
        let container = try store(messages: 250)
        let context = ModelContext(container)
        XCTAssertEqual(ChatView.listLimit(including: try message(150, in: container), in: context), 100)
        XCTAssertEqual(ChatView.listLimit(including: try message(149, in: container), in: context), 200)
        XCTAssertEqual(ChatView.listLimit(including: try message(20, in: container), in: context), 300)
        XCTAssertNil(ChatView.listLimit(including: UUID(), in: context))

        // 200 earlier messages, 110 saved in one instant, 50 later: the earliest of the 110 (by id) is 160th
        // from the end, past the first page.
        let ties = try store(messages: 0)
        let writer = ModelContext(ties)
        let saved = (0..<360).map { (i: Int) -> ChatMessage in
            let second: Int = i < 200 ? i : (i < 310 ? 200 : i - 109)
            return Self.message(sender: "ai", text: "Message \(i)", at: Self.base.addingTimeInterval(Double(second)))
        }
        saved.forEach(writer.insert)
        try writer.save()
        let firstTied = try XCTUnwrap(saved[200..<310].min { $0.id.uuidString < $1.id.uuidString }?.id)
        let reader = ModelContext(ties)
        let limit = try XCTUnwrap(ChatView.listLimit(including: firstTied, in: reader))
        let shown = ChatView.listWindow(try reader.fetch(ChatView.listDescriptor(limit: limit)), limit: limit).messages
        XCTAssertTrue(shown.contains { $0.id == firstTied }, "\(limit) messages do not reach the earliest of those saved together")
    }

    /// A history shorter than a page is shown whole, with nothing earlier to ask for; an empty one shows nothing.
    func testAShortHistoryIsShownWhole() throws {
        let context = ModelContext(try store(messages: 30))
        let window = ChatView.listWindow(try context.fetch(ChatView.listDescriptor(limit: ChatView.listPage)),
                                         limit: ChatView.listPage)
        XCTAssertEqual(window.messages.map(Self.index), Array(0..<30))
        XCTAssertFalse(window.hasEarlier)

        let empty = ModelContext(try store(messages: 0))
        let none = ChatView.listWindow(try empty.fetch(ChatView.listDescriptor(limit: ChatView.listPage)),
                                       limit: ChatView.listPage)
        XCTAssertTrue(none.messages.isEmpty)
        XCTAssertFalse(none.hasEarlier)
    }

    /// Messages saved in the same instant keep one order, by id, on both sides of the page boundary: adding a
    /// page above never shows one of them twice or skips one.
    func testMessagesWithEqualDatesKeepOneOrderAcrossThePageBoundary() throws {
        let container = try store(messages: 0)
        let writer = ModelContext(container)
        // 40 at distinct times, then 110 saved in one instant: the 100-message boundary falls among those.
        let saved = (0..<150).map { i in
            Self.message(sender: "ai", text: "Message \(i)", at: Self.base.addingTimeInterval(Double(min(i, 40))))
        }
        saved.forEach(writer.insert)
        try writer.save()
        let order = saved.sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }.map(\.id)

        let reader = ModelContext(container)
        func shown(_ limit: Int) throws -> [UUID] {
            ChatView.listWindow(try reader.fetch(ChatView.listDescriptor(limit: limit)), limit: limit).messages.map(\.id)
        }
        XCTAssertEqual(try shown(ChatView.listPage), Array(order.suffix(ChatView.listPage)),
                       "the latest page is not the last 100 by date, then id")
        XCTAssertEqual(try shown(ChatView.listPage * 2), order, "two pages are not the history by date, then id")
    }

    // MARK: - Helpers

    @MainActor
    struct Hosted {
        let window: NSWindow
        let view: NSView
        let container: ModelContainer
        var scrollView: NSScrollView? { ChatListWindowTests.scrollView(in: view) }
        var documentHeight: CGFloat? { scrollView?.documentView?.frame.height }
    }

    /// How many messages the hosted thread holds, owned here as `ChatView` owns it in the app.
    @Observable
    final class ListLimit {
        var value: Int
        init(_ value: Int) { self.value = value }
    }

    struct Thread: View {
        let limit: ListLimit
        var takeShowRequest: @MainActor () -> UUID? = { nil }
        var body: some View {
            ChatThreadView(listLimit: Binding(get: { limit.value }, set: { limit.value = $0 }),
                           takeShowRequest: takeShowRequest)
        }
    }

    /// The id of seeded message `index`.
    private func message(_ index: Int, in container: ModelContainer) throws -> UUID {
        let at = Self.base.addingTimeInterval(Double(index))
        return try XCTUnwrap(ModelContext(container).fetch(FetchDescriptor<ChatMessage>(predicate: #Predicate { $0.createdAt == at })).first?.id)
    }

    /// The list is scrolled to message `index` of `count`: the middle of what it shows sits where that message
    /// sits in a history of rows that repeat every six messages, give or take a few rows.
    private func assertShowsMessage(_ index: Int, of count: Int, in host: Hosted,
                                    file: StaticString = #filePath, line: UInt = #line) throws {
        let scroll = try XCTUnwrap(host.scrollView, file: file, line: line)
        let document = try XCTUnwrap(scroll.documentView?.frame.height, file: file, line: line)
        let shown = scroll.contentView.bounds
        let at = (Double(index) + 0.5) / Double(count)
        print("SHOWS \(index)/\(count): document \(Int(document)) visible \(Int(shown.minY))..<\(Int(shown.maxY)) "
              + "middle at \(shown.midY / document), message at \(at)")
        XCTAssertEqual(shown.midY / document, at, accuracy: 0.03,
                       "the list shows \(Int(shown.minY))..<\(Int(shown.maxY)) of \(Int(document)) pt, not message \(index)",
                       file: file, line: line)
    }

    private func hostedThread(messages count: Int, limit: ListLimit) throws -> Hosted {
        let container = try store(messages: count)
        return host(Thread(limit: limit).modelContainer(container), container: container)
    }

    private func store(messages count: Int) throws -> ModelContainer {
        let container = try ModelContainer(for: ChatMessage.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = ModelContext(container)
        for i in 0..<count {
            context.insert(Self.message(sender: i % 2 == 0 ? "human" : "ai", text: Self.text(i),
                                        at: Self.base.addingTimeInterval(Double(i))))
        }
        try context.save()
        return container
    }

    private func hosted(messages count: Int) throws -> Hosted {
        let container = try store(messages: count)
        return host(ChatView().modelContainer(container), container: container)
    }

    private func host(_ root: some View, container: ModelContainer) -> Hosted {
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 450, height: 900),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        _ = spin(host, seconds: 1)
        return Hosted(window: window, view: host, container: container)
    }

    /// Runs the main run loop for `seconds`; returns the longest single turn, in seconds.
    @discardableResult
    private func spin(_ view: NSView, seconds: Double) -> Double {
        let start = Date()
        var longest = 0.0
        while Date().timeIntervalSince(start) < seconds {
            let turn = Date()
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            longest = max(longest, Date().timeIntervalSince(turn))
        }
        return longest
    }

    static let base = Date(timeIntervalSince1970: 1_800_000_000)

    /// Which seeded message this is: its seconds after `base`.
    static func index(_ message: ChatMessage) -> Int { Int(message.createdAt.timeIntervalSince(base)) }

    static func message(sender: String, text: String, at date: Date) -> ChatMessage {
        let message = ChatMessage(sender: sender, text: text)
        message.createdAt = date
        return message
    }

    /// Mixed lengths, as a real history has: short questions, short and long answers.
    static func text(_ i: Int) -> String {
        switch i % 6 {
        case 1: "Message \(i). " + String(repeating: "The answer covers what was said in the meeting and what is still open. ", count: 6)
        case 3: "Message \(i). Here is the list:\n" + (1...8).map { "- Point \($0): the review moved the date by a week." }.joined(separator: "\n")
        default: "Message \(i). What are my tasks for today?"
        }
    }

    static func scrollView(in view: NSView) -> NSScrollView? {
        for sub in view.subviews {
            if let scroll = sub as? NSScrollView { return scroll }
            if let scroll = scrollView(in: sub) { return scroll }
        }
        return nil
    }
}
