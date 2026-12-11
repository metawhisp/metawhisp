import XCTest
@testable import MetaWhisp

/// Pins the truthful wording of the post-sign-in banner (the one that replaced
/// the Space-throwing force-activate). The banner must never claim "Pro
/// activated" unless Pro was actually granted (Rule 13 — no fabricated state),
/// and must stay silent when there's nothing real to report.
final class SignInBannerDecisionTests: XCTestCase {

    func testProActivated_withEmail() {
        let b = SignInBannerDecision.resolve(isPro: true, lastError: nil, email: "sam@example.com")
        XCTAssertEqual(b, .init(title: "Pro activated", body: "Signed in as sam@example.com"))
    }

    func testProActivated_withoutEmail_usesGenericBody() {
        let b = SignInBannerDecision.resolve(isPro: true, lastError: nil, email: nil)
        XCTAssertEqual(b?.title, "Pro activated")
        XCTAssertEqual(b?.body, "Your Pro subscription is now active.")
    }

    func testProActivated_winsOverAStaleError() {
        // isPro is authoritative; a leftover error string must not downgrade it.
        let b = SignInBannerDecision.resolve(isPro: true, lastError: "Connection error", email: "sam@example.com")
        XCTAssertEqual(b?.title, "Pro activated")
    }

    func testFailure_surfacesTheError() {
        let b = SignInBannerDecision.resolve(isPro: false, lastError: "Activation failed. Try signing in again.", email: nil)
        XCTAssertEqual(b, .init(title: "Sign-in failed", body: "Activation failed. Try signing in again."))
    }

    func testSignedInNoSubscription() {
        let b = SignInBannerDecision.resolve(isPro: false, lastError: nil, email: "sam@example.com")
        XCTAssertEqual(b, .init(title: "Signed in", body: "sam@example.com — no active subscription."))
    }

    func testBlankErrorIsIgnored_fallsThroughToSignedIn() {
        let b = SignInBannerDecision.resolve(isPro: false, lastError: "   ", email: "sam@example.com")
        XCTAssertEqual(b?.title, "Signed in")
    }

    func testNothingToReport_returnsNil() {
        // No Pro, no error, no email → handler stays silent (no empty banner).
        XCTAssertNil(SignInBannerDecision.resolve(isPro: false, lastError: nil, email: nil))
        XCTAssertNil(SignInBannerDecision.resolve(isPro: false, lastError: "  ", email: "   "))
    }

    // MARK: - A sign-in the keychain refused to save (ITER-075 step 0, US-0.4)

    /// Pro works now but will not survive a relaunch — never "Pro activated".
    func testAnUnsavedProSignInSaysItIsForThisSessionOnly() {
        let b = SignInBannerDecision.resolve(isPro: true, lastError: nil, email: "sam@example.com", unsavedStatus: -25293)
        XCTAssertEqual(b?.title, "Pro on for this session only")
        XCTAssertEqual(b?.body, LicenseRestore.writeProblemMessage(status: -25293))
    }

    func testAnUnsavedSignInWithoutProSaysItWasNotSaved() {
        let b = SignInBannerDecision.resolve(isPro: false, lastError: nil, email: "sam@example.com", unsavedStatus: -25293)
        XCTAssertEqual(b?.title, "Sign-in not saved")
        XCTAssertEqual(b?.body, LicenseRestore.signInNotSavedMessage(status: -25293))
    }

    /// Codex app review 1, P2 9 — the $5 plan is a paid one: its sign-in never says "no active subscription".
    func testTheFiveDollarPlanSaysItIsOn() {
        XCTAssertEqual(SignInBannerDecision.resolve(isPro: false, hasCloudDictation: true, lastError: nil, email: "a@example.com"),
                       .init(title: "Cloud dictation activated", body: "Signed in as a@example.com"))
    }
}
