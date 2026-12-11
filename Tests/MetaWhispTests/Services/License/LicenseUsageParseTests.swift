import XCTest
@testable import MetaWhisp

/// ITER-056 — pins the GET /api/usage response contract for the Account meter.
final class LicenseUsageParseTests: XCTestCase {

    func test_parse_fullResponse() {
        let json = #"{"balance":996.1,"used":4404.8,"limit":5400,"period_start":"2026-06-25","history":[]}"#
        let u = LicenseService.parseUsage(json.data(using: .utf8)!)
        XCTAssertEqual(u?.used ?? 0, 4404.8, accuracy: 0.01)
        XCTAssertEqual(u?.limit ?? 0, 5400, accuracy: 0.01)
        XCTAssertEqual(u?.balance ?? 0, 996.1, accuracy: 0.01)
        XCTAssertEqual(u?.periodStart, "2026-06-25")
    }

    /// Older worker without period_start still parses (meter shows no reset day).
    func test_parse_withoutPeriodStart() {
        let json = #"{"balance":100,"used":5300,"limit":5400}"#
        let u = LicenseService.parseUsage(json.data(using: .utf8)!)
        XCTAssertNotNil(u)
        XCTAssertNil(u?.periodStart)
    }

    /// TASK-26 — the server's counts per plan: seconds of dictation and meetings, the AI spend in micro-dollars, the
    /// period's end, and whether it is a trial. Legacy Pro's shared minutes come as `shared`.
    func test_parse_planCounts() {
        let json = #"{"plan":"full","trial":true,"period_start_ms":1796000000000,"period_end_ms":1798600000000,"dictation":{"used_s":600,"limit_s":18000},"meetings":{"used_s":0,"limit_s":18000},"shared":null,"ai":{"used_micro_usd":270,"limit_micro_usd":750000},"used":10,"limit":300,"balance":290,"period_start":"2026-11-29"}"#
        let u = LicenseService.parseUsage(json.data(using: .utf8)!)
        XCTAssertEqual(u?.plan, "full")
        XCTAssertEqual(u?.trial, true)
        XCTAssertEqual(u?.periodEnd, Date(timeIntervalSince1970: 1_798_600_000))
        XCTAssertEqual(u?.dictation, LicenseService.UsageInfo.Count(used: 600, limit: 18000))
        XCTAssertEqual(u?.meetings, LicenseService.UsageInfo.Count(used: 0, limit: 18000))
        XCTAssertNil(u?.shared)
        XCTAssertEqual(u?.aiShareUsed ?? -1, 270.0 / 750_000, accuracy: 1e-9)
    }

    func test_parse_legacyShared_andNoAI() {
        let json = #"{"plan":"legacy","trial":false,"period_end_ms":1798600000000,"dictation":null,"meetings":null,"shared":{"used_s":6000,"limit_s":324000},"ai":null,"used":100,"limit":5400,"balance":5300}"#
        let u = LicenseService.parseUsage(json.data(using: .utf8)!)
        XCTAssertEqual(u?.shared, LicenseService.UsageInfo.Count(used: 6000, limit: 324000))
        XCTAssertNil(u?.dictation)
        XCTAssertNil(u?.aiShareUsed)
    }

    func test_parse_garbage_returnsNil() {
        XCTAssertNil(LicenseService.parseUsage(Data("not json".utf8)))
        XCTAssertNil(LicenseService.parseUsage(Data("{\"error\":\"Missing key\"}".utf8)))
    }
}
