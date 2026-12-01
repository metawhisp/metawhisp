import AppKit
import XCTest
@testable import MetaWhisp

@MainActor
final class WindowAppOpeningTests: XCTestCase {
    private let url = URL(fileURLWithPath: "/Applications/Fixture.app")
    private let launched = Date(timeIntervalSince1970: 1)

    func testAnExplicitOpenAsksMacOSToActivateTheExistingApp() async {
        let existing = target()
        let request = WindowAppOpening(url: url, bundleID: "example.fixture", existing: existing)
        var openedURLs: [URL] = []

        let result = await request.open { url, configuration in
            openedURLs.append(url)
            XCTAssertTrue(configuration.activates)
            XCTAssertFalse(configuration.createsNewApplicationInstance)
            XCTAssertFalse(configuration.allowsRunningApplicationSubstitution)
            return existing
        }

        XCTAssertEqual(openedURLs, [url])
        XCTAssertEqual(result, existing)
    }

    func testAnExistingAppCannotBeSubstitutedOrRelaunchedDuringOpen() async {
        let request = WindowAppOpening(url: url, bundleID: "example.fixture", existing: target())
        for wrong in [target(pid: 71), target(launched: launched.addingTimeInterval(1)),
                      target(bundleID: "example.other")] {
            let result = await request.open { _, _ in wrong }
            XCTAssertNil(result)
        }
    }

    func testAColdOpenAcceptsOnlyTheRequestedBundleAndRejectsCancellation() async {
        let request = WindowAppOpening(url: url, bundleID: "example.fixture", existing: nil)
        let expected = target()
        let wrong = target(bundleID: "example.other")
        let opened = await request.open { _, _ in expected }
        let substituted = await request.open { _, _ in wrong }
        let cancelled = await Task { @MainActor in
            await request.open { _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return expected
            }
        }.value
        XCTAssertEqual(opened, expected)
        XCTAssertNil(substituted)
        XCTAssertNil(cancelled)
    }

    private func target(pid: pid_t = 70, launched: Date? = nil, bundleID: String = "example.fixture") -> WindowTarget {
        WindowTarget(pid: pid, launched: launched ?? self.launched, bundleID: bundleID, app: "Fixture")
    }
}
