import Foundation

/// The browser of an errand in the user's window (ITER-084): there is none. Every call fails — nothing in the errand
/// asks it, and one that did would act nowhere — so the run's browser part can never open a tab for a window errand.
final class NoBrowser: BrowserBridge {
    struct None: Error {}

    func openTab(_ url: URL) async throws -> BrowserTab { throw None() }
    func isLoading(_ tab: BrowserTab) async throws -> Bool { throw None() }
    func run(_ javascript: String, in tab: BrowserTab) async throws -> String { throw None() }
    func runAwaiting(_ javascript: String, in tab: BrowserTab) async throws -> String { throw None() }
    func closeTab(_ tab: BrowserTab) async throws { throw None() }
    func frames(of tab: BrowserTab) async throws -> FrameListing { throw None() }
    func events(in tab: BrowserTab) -> [BrowserEvent] { [] }
    func approve(_ act: ApprovedAct?, in tab: BrowserTab) {}
    func history(of tab: BrowserTab) async throws -> BrowserHistory { throw None() }
    func goBack(to entry: Int, in tab: BrowserTab) async throws { throw None() }
    func windowsOpened(in tab: BrowserTab) -> [String] { [] }
    func lend(_ tab: BrowserTab) async {}
    func reclaim(_ tab: BrowserTab) async {}
    func show(_ tab: BrowserTab) async {}
    func holdSends(_ held: Bool, in tab: BrowserTab) async -> Bool { false }
}
