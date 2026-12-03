import XCTest
@testable import MetaWhisp

/// TASK-28 — which page's address names the browser window, and how reads are kept from piling up.
final class BrowserTabAddressTests: XCTestCase {

    /// A window can hold more than one page: Dia's assistant beside the tab, Arc's split view. The tab is the
    /// biggest; a side panel found first in the tree must not stand for it.
    func testTheBiggestPageWithAnAddressNamesTheWindow() {
        let sidebar = BrowserTabAddress.Area(url: URL(string: "https://example.com/assistant"),
                                             size: CGSize(width: 360, height: 900))
        let meet = BrowserTabAddress.Area(url: URL(string: "https://meet.google.com/abc-defg-hij"),
                                          size: CGSize(width: 1400, height: 900))
        XCTAssertEqual(BrowserTabAddress.pick([sidebar, meet]), meet.url)
        XCTAssertEqual(BrowserTabAddress.pick([meet, sidebar]), meet.url)
    }

    /// A page that names no address is passed over; no page at all names nothing.
    func testAPageWithoutAnAddressIsPassedOver() {
        let blank = BrowserTabAddress.Area(url: nil, size: CGSize(width: 2000, height: 1000))
        let page = BrowserTabAddress.Area(url: URL(string: "https://meet.google.com/abc-defg-hij"),
                                          size: CGSize(width: 800, height: 600))
        XCTAssertEqual(BrowserTabAddress.pick([blank, page]), page.url)
        XCTAssertNil(BrowserTabAddress.pick([]))
        XCTAssertNil(BrowserTabAddress.pick([blank]))
    }

    /// The detector asks every second; a browser that stops answering must not collect a new walk each second.
    /// One read per app at a time; the next one starts once the first has ended.
    func testOneReadPerAppAtATime() {
        let reads = BrowserTabAddress.InFlight()
        XCTAssertTrue(reads.begin(42))
        XCTAssertFalse(reads.begin(42))
        XCTAssertTrue(reads.begin(7))
        reads.end(42)
        XCTAssertTrue(reads.begin(42))
    }

    /// Codex review of TASK-28, round 2: a read that could not be made — busy, past the deadline, an Accessibility
    /// call that failed, a walk that ran out of budget before it found a page — is "unknown", never "no address",
    /// and never an old address either. A walk that was complete and found no page is "none".
    func testAWalkSaysWhatItKnows() {
        let meet = BrowserTabAddress.Area(url: URL(string: "https://meet.google.com/abc-defg-hij"),
                                          size: CGSize(width: 1400, height: 900))
        let blank = BrowserTabAddress.Area(url: nil, size: CGSize(width: 1400, height: 900))
        XCTAssertEqual(BrowserTabAddress.outcome(areas: [meet], incomplete: false), .address(meet.url!))
        // Codex review, round 3: with the main page's address unread and a side panel's read, the panel's address
        // would say "no call". An incomplete read proves nothing, whatever it found.
        let sidebar = BrowserTabAddress.Area(url: URL(string: "https://example.com/assistant"),
                                             size: CGSize(width: 360, height: 900))
        XCTAssertEqual(BrowserTabAddress.outcome(areas: [blank, sidebar], incomplete: true), .unknown)
        XCTAssertEqual(BrowserTabAddress.outcome(areas: [meet], incomplete: true), .unknown)
        XCTAssertEqual(BrowserTabAddress.outcome(areas: [], incomplete: false), BrowserTabAddress.Page.none)
        XCTAssertEqual(BrowserTabAddress.outcome(areas: [blank], incomplete: false), BrowserTabAddress.Page.none)
        XCTAssertEqual(BrowserTabAddress.outcome(areas: [], incomplete: true), .unknown)
        XCTAssertEqual(BrowserTabAddress.outcome(areas: [blank], incomplete: true), .unknown)
    }

    /// Codex review of TASK-28, P2: a read cancelled before its work started left its app marked as read under way
    /// for good, and no address of that browser was read again. The mark is taken inside the work.
    @MainActor
    func testACancelledReadLeavesNoMark() async {
        let pid: pid_t = 999_999
        let task = Task { @MainActor in _ = await BrowserTabAddress.read(pid: pid, bundleID: "com.google.Chrome") }
        task.cancel()
        _ = await task.value
        XCTAssertTrue(BrowserTabAddress.reads.begin(pid), "a cancelled read must not keep the app marked")
        BrowserTabAddress.reads.end(pid)
    }
}
