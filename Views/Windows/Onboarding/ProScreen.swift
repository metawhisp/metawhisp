import SwiftUI

/// Screen 4 of 4 — Free or a plan, once, after the first words (US4). TASK-26 (owner, 2026-12-02): two cards — $5 a
/// month for cloud dictation, and $15 a month for everything, marked with its trial, 7 days for $1.99 — from one list
/// (PlanFacts), and Free as the second capsule beside Choose a plan, never a grey link. Choose a plan opens the site's
/// account page, where both are bought, and the onboarding is done. Every paid feature already open (Full, legacy
/// Pro): "You have Pro", and Continue. The $5 plan is offered the plans, its own card marked.
/// The Target window shows the same screen with its own buttons (`Actions`, ITER-085).
struct ProScreen: View {
    enum Offer: Equatable { case plans, youHavePro }

    static let free = "Continue with Free"
    /// The width of each capsule in the pair.
    static let pairWidth: CGFloat = 210
    static let getPro = "Choose a plan"
    static let yourPlan = "Your plan"
    static let youHavePro = "You have Pro"
    static let proceed = "Continue"

    static func offer(plan: LicensePlan) -> Offer { plan.fullAccess ? .youHavePro : .plans }

    /// What the screen's buttons do: the onboarding's flow, or the Target window's.
    struct Actions {
        var back: @MainActor () -> Void
        var free: @MainActor () -> Void
        var getPro: @MainActor () -> Void
        var signIn: @MainActor () -> Void
        /// Continue, on "You have Pro".
        var continueAsPro: @MainActor () -> Void
        var freeTitle = ProScreen.free
    }

    let actions: Actions
    /// The browser did not open the account page: the link is shown, with Copy.
    let accountLinkShown: Bool
    @ObservedObject var license: LicenseService
    /// The cards arrive together, after the screen.
    @State private var shown = false

    var body: some View {
        switch Self.offer(plan: license.licensePlan) {
        case .plans: plans
        case .youHavePro: youHavePro
        }
    }

    private var plans: some View {
        OnboardingPage {
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 12) {
                    PlanCard(plan: PlanFacts.transcription, mark: license.licensePlan == .transcription ? Self.yourPlan : nil, highlighted: false)
                    PlanCard(plan: PlanFacts.full, mark: PlanFacts.trial, highlighted: true)
                }
                // As tall as their words, the taller card setting both: the stage offers all its height, and the
                // cards took it, empty below their lines (release gate, 2026-12-03).
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: OnboardingStyle.column)
                .modifier(Arrival(shown: shown))
                if accountLinkShown {
                    AccountLinkFallback().padding(.top, 8)
                } else {
                    AlreadyHaveProButton { actions.signIn() }.padding(.top, 14)
                }
            }
        } leading: {
            Button("Back") { actions.back() }.buttonStyle(OnboardingTextButtonStyle())
        } center: {
            HStack(spacing: 12) {
                // As wide as each other, as the mockup draws the pair.
                Button(actions.freeTitle) { actions.free() }
                    .buttonStyle(CapsuleButtonStyle(kind: .glass, minWidth: Self.pairWidth))
                Button { actions.getPro() } label: { ArrowLabel(text: Self.getPro) }
                    .buttonStyle(CapsuleButtonStyle(minWidth: Self.pairWidth))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .task { withAnimation(.easeOut(duration: 0.28)) { shown = true } }
    }

    private var youHavePro: some View {
        OnboardingPage {
            VStack(spacing: 14) {
                Image(systemName: "checkmark")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 78, height: 78)
                    .background(Circle().fill(LinearGradient(colors: [Color(red: 0.26, green: 0.89, blue: 0.46),
                                                                      Color(red: 0.12, green: 0.62, blue: 0.28)],
                                                             startPoint: .top, endPoint: .bottom)))
                    .shadow(color: MW.idle.opacity(0.32), radius: 20, y: 16)
                    .accessibilityHidden(true)
                OnboardingTitle(text: Self.youHavePro)
            }
        } leading: {
            Button("Back") { actions.back() }.buttonStyle(OnboardingTextButtonStyle())
        } center: {
            Button { actions.continueAsPro() } label: { ArrowLabel(text: Self.proceed) }
                .buttonStyle(CapsuleButtonStyle())
                .keyboardShortcut(.defaultAction)
        }
    }
}

/// One plan: its name, its price a month, what it gives (PlanFacts), and a mark — the trial, or "Your plan".
private struct PlanCard: View {
    let plan: PlanFacts.Plan
    let mark: String?
    let highlighted: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(plan.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(MW.textPrimary)
                Spacer(minLength: 8)
                if let mark {
                    Text(mark)
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(highlighted ? Color(red: 0.02, green: 0.17, blue: 0.07) : MW.textPrimary)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background(Capsule().fill(highlighted ? Color(red: 0.19, green: 0.82, blue: 0.35) : Color.primary.opacity(0.12)))
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(plan.price).font(.system(size: 34, weight: .semibold)).tracking(-0.6).foregroundStyle(MW.textPrimary)
                Text(plan.per).font(.system(size: 15, weight: .medium)).foregroundStyle(Color.primary.opacity(0.75))
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(plan.lines, id: \.self) { line in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(MW.textPrimary)
                            .accessibilityHidden(true)
                        Text(line).font(.system(size: 13)).foregroundStyle(Color.primary.opacity(0.78))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(maxWidth: .infinity, minHeight: 190, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(OnboardingStyle.box))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(highlighted ? Color.primary.opacity(0.55) : MW.border, lineWidth: highlighted ? 1.2 : 0.5))
        .accessibilityElement(children: .combine)
    }
}
