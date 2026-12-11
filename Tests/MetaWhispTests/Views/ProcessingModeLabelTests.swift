import XCTest
@testable import MetaWhisp

/// TASK-30 — the window's mode label says where text goes by the one route: a local model that is loaded but not
/// chosen by the route is not "local", and text that goes to the user's provider is not "on-device".
final class ProcessingModeLabelTests: XCTestCase {
    private func label(cloudDictation: Bool = false, _ route: TextRoute.Kind, asksModel: Bool = true,
                       otherCloud: Bool = false) -> String {
        MainWindowView.processingModeLabel(cloudDictation: cloudDictation, textRoute: route, asksModel: asksModel,
                                           otherCloud: otherCloud)
    }

    func testTextThatGoesToAProviderIsCloud() {
        XCTAssertEqual(label(.ownKey), "on-device+cloud")
        XCTAssertEqual(label(.pro), "on-device+cloud")
        XCTAssertEqual(label(cloudDictation: true, .ownKey), "cloud")
    }

    func testTheLocalModelIsNamedOnlyWhenTheRouteIsLocal() {
        XCTAssertEqual(label(.local), "on-device+local")
        XCTAssertEqual(label(.local, otherCloud: true), "on-device+local+cloud")
        XCTAssertEqual(label(cloudDictation: true, .local), "local+cloud")
    }

    func testNothingSentIsOnDevice() {
        XCTAssertEqual(label(.ownKey, asksModel: false), "on-device")
        XCTAssertEqual(label(.none), "on-device")
    }
}
