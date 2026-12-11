import XCTest
@testable import MetaWhisp

/// D5 / TASK-26 — the plans screen, once, after the first words (US4): the two monthly plans from one list, and
/// Back | Continue with Free | Choose a plan. Choose a plan opens metawhisp.com/account/ and finishes the onboarding;
/// every paid feature already open sees "You have Pro" with Continue (P1.10). The account page is a fake that opens or
/// not as told.
@MainActor
final class ProScreenTests: XCTestCase {
    private var fixture: OnboardingFixture!

    override func setUpWithError() throws {
        fixture = try OnboardingFixture()
        fixture.permissions = OnboardingPermissions(microphone: .allowed, accessibility: true)
    }

    override func tearDownWithError() throws {
        fixture.tearDown()
    }

    private func proScreen() -> OnboardingFlow {
        fixture.defaults.set(OnboardingFlow.Screen.pro.rawValue, forKey: OnboardingFlow.resumeKey)
        let flow = fixture.flow()
        XCTAssertEqual(flow.screen, .pro)
        return flow
    }

    // MARK: - The words

    /// TASK-26 — two plans, from one list (PlanFacts): $5 a month for cloud dictation, $15 a month for everything with
    /// its trial; the old yearly price, its saving and its count are gone with the yearly plan.
    func testTheTwoPlansFromOneList() {
        XCTAssertEqual([PlanFacts.transcription.price, PlanFacts.full.price], ["$5", "$15"])
        XCTAssertEqual(PlanFacts.trial, "7 days for $1.99")
        let words = (PlanFacts.transcription.lines + PlanFacts.full.lines).joined(separator: " ").lowercased()
        XCTAssertFalse(words.contains("5,400") || words.contains("$30") || words.contains("year"), "nothing of the old plan")
    }

    func testTheFooterWords() {
        XCTAssertEqual(ProScreen.free, "Continue with Free")
        XCTAssertEqual(ProScreen.getPro, "Choose a plan")
        XCTAssertEqual(ProScreen.youHavePro, "You have Pro")
        XCTAssertEqual(ProScreen.proceed, "Continue")
    }

    // MARK: - Free or a plan

    /// D3 / P1.10 — every paid feature already open is not offered a plan: "You have Pro" with Continue. The $5 plan
    /// is offered the plans, to move up.
    func testFullAndLegacyProSeeYouHavePro_FreeAndFiveDollarsSeeThePlans() {
        XCTAssertEqual(ProScreen.offer(plan: .free), .plans)
        XCTAssertEqual(ProScreen.offer(plan: .transcription), .plans)
        XCTAssertEqual(ProScreen.offer(plan: .full), .youHavePro)
        XCTAssertEqual(ProScreen.offer(plan: .legacy), .youHavePro)
    }

    /// D1 / D8 — Get Pro opens the site and finishes the onboarding. The app asks no network for it: offline, the
    /// browser opens all the same with its own page, and the onboarding finishes as well.
    func testGetProOpensTheSiteAndFinishesTheOnboarding() {
        let flow = proScreen()
        flow.getPro()
        XCTAssertEqual(fixture.accountPageOpens, 1)
        XCTAssertEqual(fixture.endings, [.getPro])
        XCTAssertTrue(fixture.defaults.bool(forKey: "hasCompletedOnboarding"))
    }

    /// D2 — the browser does not open: the link is shown with Copy, and the onboarding stays so it can be read.
    func testABrowserThatDoesNotOpenShowsTheLinkAndTheOnboardingStays() {
        fixture.browserOpens = false
        let flow = proScreen()
        flow.getPro()
        XCTAssertTrue(flow.accountLinkShown)
        XCTAssertEqual(fixture.endings, [])
        XCTAssertEqual(flow.screen, .pro)
        XCTAssertFalse(fixture.defaults.bool(forKey: "hasCompletedOnboarding"))
    }

    /// D7 — Continue with Free finishes, and opens nothing of Pro.
    func testContinueWithFreeFinishesAndOpensNothing() {
        let flow = proScreen()
        flow.complete(.free)
        XCTAssertEqual(fixture.endings, [.free])
        XCTAssertEqual(fixture.accountPageOpens, 0)
    }

    /// "Already have Pro? Sign in" opens the same page; the user comes back to "You have Pro" once the site's
    /// "Open in MetaWhisp" signs the app in.
    func testSignInOpensTheSamePageAndTheOnboardingStays() {
        let flow = proScreen()
        flow.signIn()
        XCTAssertEqual(fixture.accountPageOpens, 1)
        XCTAssertEqual(fixture.endings, [])
        XCTAssertEqual(flow.screen, .pro)
    }
}
