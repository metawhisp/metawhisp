import Foundation

/// Access check for the "smart features need an API key or Pro" reminder bar
/// (ITER-047 Element B) — and, for chat, MetaChat's real gate: `ChatService.send`
/// asks `hasForChat` before it saves anything (ITER-079).
///
/// TASK-30 — both read the one route every feature uses (`TextRoute`): a
/// feature has access when its text has somewhere to go.
enum LLMAccess {
    /// Generic gate — used by Tasks / Memories (and most extraction services).
    static func has(route: TextRoute) -> Bool {
        route != .none
    }

    /// Chat gate. ITER-051 F1.5 — a ready local LLM counts: MetaChat runs
    /// through the text agentic loop (read-only search tools work; mutations
    /// use the same confirm flow).
    static func hasForChat(route: TextRoute) -> Bool {
        route != .none
    }
}
