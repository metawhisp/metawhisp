import Foundation

/// TASK-46 — whether the call a recording holds is still on, from its app's audio (owner D1: a recording runs until
/// the user leaves the call). `unknown` without audio data or before a call was seen: the end rules stay as they were.
enum RecordingCall: Equatable { case unknown, live, letGo }

/// TASK-46 — while a recording runs, tells when the user moved to another call, so that call becomes its own recording
/// (owner D1, 2026-12-08: a recording runs until the user leaves the call; another call is a new recording; the
/// calendar cuts nothing). Fed once a tick with the room in front and the call apps' audio (`CallMicState`).
///
/// A call is a room key in front (`CallIdentity`, browsers) or a native call app's `app:<bundle>#n` (`CallMicState`).
/// The recording's call is the first one the user is in (or the one it was started for: `init(seed:)`). Calls seen during the
/// recording never count as new, so tabbing away and back keeps it. A call not seen before replaces it:
/// - **fast**: it stayed `fastSeconds` and the recording's call app let go of its call (no mic, no sound) after the
///   call was last live — the user left the call, then joined this one;
/// - **slow**: it stayed `slowSeconds`, whatever the recording's call does — an old tab of another room in front
///   while the call goes on is no move for a minute (and is one after that: owner D1, the user is on another call's
///   page; known limit when it is only a glance).
/// Either way the new call must play sound: the user joined it (owner D3). A waiting room takes the mic and plays
/// nobody. When the new call is in the same browser as the call going on, that browser's sound cannot tell them
/// apart. Without audio data (before macOS 14.4) only the slow way is left, on the page alone.
@MainActor
struct CallChangeTracker {
    /// The app's rule for "a call", the same 10 s the start of a recording waits for.
    static let fastSeconds = TimeInterval(MeetingAutoStartGate.sustainedSecondsRequired)
    static let slowSeconds: TimeInterval = 60

    enum Front: Equatable {
        /// A call room's page in front, in this browser (`CallMicHolders.appKey`).
        case room(String, app: String)
        /// The window in front is no call room.
        case noRoom
        /// A browser's call page whose call has no room key (Teams on the web): no room decides for it, so
        /// to this tracker it is `noRoom`. The hold on a call stopped by hand tells it as another call in front
        /// (`RecordingCallWatch.followHeld`).
        case callWithoutRoom(app: String)
        /// The page in front could not be read: nothing is concluded from this tick.
        case unknown
    }

    private var current: (id: String, app: String)?
    /// The last moment the recording's call was in view and its app took the mic or played sound.
    private var lastLive: Date?
    private var seen = Set<String>()
    private var candidate: (id: String, since: Date)?

    init() {}

    /// A recording started for a call the tracker of the previous recording confirmed.
    init(seed identity: String, app: String, at now: Date) {
        current = (identity, app)
        seen = [identity]
        lastLive = now
    }

    /// One tick. `mic` is nil without audio data. Returns the new call when the user moved to it, else nil.
    mutating func observe(front: Front, mic: CallMicState?, at now: Date) -> String? {
        if front == .unknown { return nil }
        var calls: [String: String] = [:]
        if case let .room(id, app) = front { calls[id] = app }
        for id in mic?.nativeIdentities ?? [] { calls[id] = Self.app(ofNative: id) }

        guard let current else {
            // The first call the user is in is the recording's, the room in front before a native app's: joined, it
            // plays the others (owner D3), as a move's call must. A room nobody plays (a tab of a call that ended
            // before the recording began) taken here read as live for good, its app having let go before it was
            // taken: no end rule ever ran (independent review of I46-5c6, #1).
            let joined = calls.filter { mic?.isPlaying($0.value) ?? true }
            if case let .room(id, app) = front, joined[id] != nil {
                self.current = (id, app)
            } else if let id = joined.keys.min() {
                self.current = (id, Self.app(ofNative: id))
            } else {
                return nil
            }
            seen = Set(joined.keys)
            lastLive = now
            return nil
        }
        if calls[current.id] != nil {
            // Once its app let go of it, the call is live again only when the user rejoins: its app plays the others,
            // as a new call's must (owner D3). The same room's waiting page takes the mic and plays nobody (Codex
            // review of 1.5.3, C3).
            let left = lastLive.map { mic?.letGo(current.app, since: $0) ?? false } ?? false
            if left ? mic?.isPlaying(current.app) ?? true : mic?.isActive(current.app) ?? true { lastLive = now }
        }

        guard let next = calls.keys.filter({ !seen.contains($0) }).min() else {
            candidate = nil
            return nil
        }
        if candidate?.id != next { candidate = (next, now) }
        guard let since = candidate?.since else { return nil }
        let stayed = now.timeIntervalSince(since)
        let left = lastLive.map { mic?.letGo(current.app, since: $0) ?? false } ?? false
        // Joined: the new call plays the others (owner D3). A waiting room takes the mic but plays nobody.
        let joined = mic?.isPlaying(calls[next] ?? "") ?? true
        guard joined, stayed >= Self.slowSeconds || (stayed >= Self.fastSeconds && left) else { return nil }

        self.current = (next, calls[next] ?? current.app)
        seen.formUnion(calls.keys)
        lastLive = now
        candidate = nil
        return next
    }

    /// The recording's call, once one was seen.
    var call: (id: String, app: String)? { current }

    /// The recording's call: `letGo` once its app let go of it after it was last live, else `live`.
    func callState(mic: CallMicState?) -> RecordingCall {
        guard let mic, let current, let lastLive else { return .unknown }
        return mic.letGo(current.app, since: lastLive) ? .letGo : .live
    }

    /// `app:us.zoom.xos#2` → `us.zoom.xos`.
    private static func app(ofNative id: String) -> String {
        let bundle = id.dropFirst(CallMicState.nativePrefix.count)
        return String(bundle.prefix { $0 != "#" })
    }
}
