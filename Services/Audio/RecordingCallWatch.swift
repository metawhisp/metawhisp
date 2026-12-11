import Foundation

/// TASK-46 — the meeting loop's hold on the recording's call, kept across its 1-second ticks: the call apps' audio
/// (`CallMicState`, read every tick) and one `CallChangeTracker` for the recording the app started. A recording started
/// by hand gets none: the person ends it (owner, 2026-05-02), so no move to another call is told for it.
@MainActor
struct RecordingCallWatch {
    /// Whether this Mac can read the call apps' audio (`CallMicHolders`: macOS 14.4 and later).
    let audioSupported: Bool
    private var audio = CallMicState()
    /// The last read failed: nothing is concluded from this tick.
    private var audioKnown = true
    /// The tracker of the recording the app started last, by the recorder's generation; kept after that recording
    /// ends, until the next one starts.
    private var recording: (generation: Int, tracker: CallChangeTracker)?
    /// That recording's call, held after the person stopped it by hand (`stoppedByHand`): followed tick by tick by
    /// the recording's own tracker, as during the recording (`followHeld`). `since`: when the person was last in it.
    /// `callWithoutRoomSince`: when a call page with no room came in front, playing. nil when nothing is held, and once
    /// the next recording starts.
    private var held: (tracker: CallChangeTracker, since: Date, callWithoutRoomSince: Date?)?

    init(audioSupported: Bool) {
        self.audioSupported = audioSupported
    }

    /// The call apps' audio; nil on a Mac that cannot read it.
    var mic: CallMicState? { audioSupported ? audio : nil }

    /// One read of the call apps' audio. A failed read (nil) keeps what was known and concludes nothing this tick.
    mutating func hear(_ read: (input: Set<String>, output: Set<String>)?, at now: Date) {
        guard audioSupported else { return }
        audioKnown = read != nil
        if let read { audio.observe(input: read.input, output: read.output, at: now) }
    }

    /// Whether `app` plays a call the user joined (a waiting room takes the mic and plays nobody): nil without audio,
    /// where the room alone decides as before; false when this tick's read failed or no call app is named.
    func joined(_ app: String?) -> Bool? {
        guard audioSupported else { return nil }
        guard audioKnown, let app else { return false }
        // Two calls in one browser share its sound: while the stopped call is held, its app's sound is that call's
        // (independent re-review #1).
        if lastCallHeld, held?.tracker.call?.app == app { return false }
        return audio.isPlaying(app)
    }

    /// The app started recording `generation`: for `seed` when the user moved there from another call, else for the
    /// first call seen.
    mutating func began(generation: Int, seed: (id: String, app: String)?, at now: Date) {
        let tracker = seed.map { CallChangeTracker(seed: $0.id, app: $0.app, at: now) } ?? CallChangeTracker()
        recording = (generation, tracker)
        held = nil
    }

    /// One tick of recording `generation`: the call the user moved to, else nil. A move is told before the recording
    /// it ends is stopped, so the tracker keeps the call the user left: that stop reads it (`meetingCall`), and the
    /// next recording gets its own tracker, seeded with the call moved to.
    mutating func observe(front: CallChangeTracker.Front, generation: Int, at now: Date) -> (id: String, app: String)? {
        guard audioKnown, var current = recording, current.generation == generation else { return nil }
        guard current.tracker.observe(front: front, mic: mic, at: now) != nil else {
            recording = current
            return nil
        }
        return current.tracker.call
    }

    /// Whether recording `generation`'s call is still on (`CallChangeTracker.callState`); unknown for any other, and
    /// when this tick's read failed: the last good read's live or let-go is not now's (review I46-5b).
    func callState(generation: Int) -> RecordingCall {
        guard audioKnown, let current = recording, current.generation == generation else { return .unknown }
        return current.tracker.callState(mic: mic)
    }

    /// The call of the last recording the app started, kept after it ended: that call's tab left in front is not the
    /// next event's call (`CalendarAutoStartRetry.inEventsCall`).
    var lastCall: String? { recording?.tracker.call?.id }

    /// The call in front as calls are named here (`lastCall`): a browser's room, or a call app's own call, which
    /// shows no room — `app:<bundle>#n` while it is active, `app:<bundle>` where its audio is not known. nil for a
    /// page with no room.
    func frontCall(room: String?, app: String?) -> String? {
        if let room { return room }
        guard let app, CallMicState.isNative(app) else { return nil }
        return mic?.call(of: app) ?? CallMicState.nativePrefix + app
    }

    /// The person stopped recording `generation` by hand. Its call is held while they stay in it (`lastCallHeld`): no
    /// event's retry takes it (`CalendarAutoStartRetry.inEventsCall`), and its app plays no other call (`joined`).
    /// Nothing is held when the recording's tracker already saw them leave it (its app let go after it was last live:
    /// Leave, a waiting room of the next call, then the stop — final re-review, P1). Else they are in it from the
    /// stop, or from the start of the quiet its app was in at the stop: Leave then the stop ends the hold once the
    /// quiet lasts (MiniMax re-review #3). Returns whether the call is known — held, or already left — so the stop
    /// refuses no event (owner D3: B waits for its own call). Not known without audio data, where neither a leave nor a
    /// join can be told, nor when the recording saw no call: the event running now is then refused as before
    /// (`MeetingAutoStartGate.stoppedByHand`).
    @discardableResult
    mutating func stoppedByHand(generation: Int, at now: Date) -> Bool {
        guard audioSupported, let current = recording, current.generation == generation,
              let call = current.tracker.call else { return false }
        held = current.tracker.callState(mic: audio) == .letGo ? nil
            : (current.tracker, audio.quietStart(of: call.app) ?? now, nil)
        return true
    }

    /// One tick while nothing records: the held call is followed by the recording's own tracker. A move to another
    /// call (`CallChangeTracker`: ten seconds after the held call let go, or a minute in front) ends the hold. A call
    /// page with no room (Teams on the web) is no call to the tracker, so nothing it does tells the person moved
    /// there: a minute of that page in front, playing, does — the tracker's slow rule (final re-review, P1).
    mutating func followHeld(front: CallChangeTracker.Front, at now: Date) {
        guard audioKnown, var current = held else { return }
        if current.tracker.observe(front: front, mic: mic, at: now) != nil { held = nil; return }
        switch front {
        case let .callWithoutRoom(app) where audio.isPlaying(app):
            let since = current.callWithoutRoomSince ?? now
            guard now.timeIntervalSince(since) < CallChangeTracker.slowSeconds else { held = nil; return }
            current.callWithoutRoomSince = since
        case .unknown:
            break
        default:
            current.callWithoutRoomSince = nil
        }
        held = current
    }

    /// The person stopped the last recording by hand and is still in its call: its app has not let go of it since
    /// the stop, and they have not moved to another call. Over at the leave or the move, or once the next recording
    /// starts.
    var lastCallHeld: Bool {
        guard let held, let call = held.tracker.call else { return false }
        return !audio.letGo(call.app, since: held.since)
    }

    /// The call a meeting of recording `generation` goes by (TASK-46 46.6): its room, or for a call app's own call the
    /// app — its count of calls (`#n`) tells a rejoin from a new call by the audio alone, and a rejoin is one meeting.
    /// nil for any other recording, or when it saw no call.
    func meetingCall(generation: Int) -> String? {
        guard let current = recording, current.generation == generation, let id = current.tracker.call?.id else { return nil }
        return id.hasPrefix(CallMicState.nativePrefix) ? String(id.prefix { $0 != "#" }) : id
    }

    /// The room of a call; nil for a call app's own call (`CallMicState.nativeIdentities`).
    static func room(of call: (id: String, app: String)) -> String? {
        call.id.hasPrefix(CallMicState.nativePrefix) ? nil : call.id
    }

    /// The name a call moved to goes by: what the window in front calls it when that window is the call's app, else
    /// the call app's own name.
    static func name(of call: (id: String, app: String), frontCallName: String?, frontApp: String?) -> String? {
        if frontApp == call.app, let frontCallName { return frontCallName }
        return SystemAudioCaptureService.alwaysCallBundleIDs.first { $0.key.lowercased() == call.app }?.value
    }
}
