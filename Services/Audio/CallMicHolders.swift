import CoreAudio
import Foundation

/// TASK-46 — which call apps hold the microphone and play sound right now, from CoreAudio's process list (macOS 14.4
/// and later; no permission is needed). A window cannot say whether its call is still on: a Meet page stays on the
/// room's address after "Leave call", and any Zoom window reads as a call. The app's audio can: a call that was left
/// stops taking the mic and stops playing the others. See `CallMicState` for what is made of it.
@MainActor
enum CallMicHolders {

    /// Whether this Mac can read the call apps' audio at all.
    static var supported: Bool {
        if #available(macOS 14.4, *) { return true }
        return false
    }

    /// The apps holding the mic and the apps playing sound, as app keys (`appKey`); nil before macOS 14.4 and when
    /// the read failed.
    static func read() -> (input: Set<String>, output: Set<String>)? {
        guard #available(macOS 14.4, *), let processes = processObjects() else { return nil }
        return fold(processes.map { (bundleID(of: $0), flag($0, kAudioProcessPropertyIsRunningInput),
                                     flag($0, kAudioProcessPropertyIsRunningOutput)) })
    }

    /// The call surface a process belongs to, lowercased: a browser (its helpers included; Safari's audio runs in
    /// WebKit's GPU process) or a native call app. Anything else — MetaWhisp itself included — is no call: nil.
    static func appKey(_ bundleID: String) -> String? {
        let lower = bundleID.lowercased()
        if lower.hasPrefix("com.apple.webkit.gpu") { return "com.apple.safari" }
        let surfaces = BrowserIdentity.known.union(SystemAudioCaptureService.alwaysCallBundleIDs.keys)
            .map { $0.lowercased() }
        // The most specific match, so the answer never depends on the set's order.
        return surfaces.filter { lower == $0 || lower.hasPrefix($0 + ".") }.max { $0.count < $1.count }
    }

    static func holders(_ bundleIDs: [String]) -> Set<String> {
        Set(bundleIDs.compactMap(appKey))
    }

    /// One read of the process list, by call surface. A call surface whose state could not be read makes the whole
    /// read unknown: taken as quiet, it would read as its call ending (review S2-R2). So does an active process whose
    /// app could not be read (`bundle` nil): it may be the call's (review I46-3-4 #4); a silent one adds nothing to
    /// the read whatever its app. An empty app id is a tool with no app, such as a command-line tool: no call (3 of 60
    /// audio processes on the owner's Mac, 2026-12-08, none failed).
    static func fold(_ processes: [(bundle: String?, input: Bool?, output: Bool?)]) -> (input: Set<String>, output: Set<String>)? {
        var input = Set<String>(), output = Set<String>()
        for process in processes {
            guard let bundle = process.bundle else {
                if process.input == false, process.output == false { continue }
                return nil
            }
            guard let key = appKey(bundle) else { continue }
            guard let takesMic = process.input, let plays = process.output else { return nil }
            if takesMic { input.insert(key) }
            if plays { output.insert(key) }
        }
        return (input, output)
    }

    // MARK: - CoreAudio (macOS 14.4+), as the reference reads it

    @available(macOS 14.4, *)
    private static func processObjects() -> [AudioObjectID]? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        guard count > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return nil }
        return objects
    }

    @available(macOS 14.4, *)
    private static func flag(_ process: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    @available(macOS 14.4, *)
    private static func bundleID(of process: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &unmanaged) {
            AudioObjectGetPropertyData(process, &address, 0, nil, &size, $0)
        }
        // nil: the read failed; "": a process with no app.
        guard status == noErr else { return nil }
        return unmanaged?.takeRetainedValue() as String? ?? ""
    }
}

/// TASK-46 — a call app's call, told from its audio, tick by tick.
///
/// An app **let go** of its call when it neither took the mic nor played sound for `letGoSeconds`: a call that was
/// left stops both. A muted call keeps playing the others, so muting is not letting go; a headset connecting restarts
/// the audio for a second or two, which is under the bar (the reference splits releases the same way: a release with
/// sound still playing is mute-like, without it the call ended).
///
/// A native call app's call is `app:<bundle>#n` while it holds the mic; n grows each time it takes the mic again
/// after letting go (owner D2, 2026-12-08: the call is over when the user left it; a call joined after that is a new
/// one). Browsers get no such identity: their calls are told apart by room (`CallIdentity`).
@MainActor
struct CallMicState {
    static let letGoSeconds: TimeInterval = 3
    /// What starts a native call app's call identity, `app:<bundle>#n`.
    static let nativePrefix = "app:"

    private var lastInput = Set<String>()
    private var lastOutput = Set<String>()
    /// When each app's present quiet stretch (no mic, no sound) began.
    private var quietSince: [String: Date] = [:]
    /// The start of each app's latest quiet stretch that lasted `letGoSeconds`.
    private var letGoAt: [String: Date] = [:]
    /// When each app last took the mic.
    private var tookMicAt: [String: Date] = [:]
    private var generation: [String: Int] = [:]
    private var seen = Set<String>()

    var nativeIdentities: Set<String> {
        Set(lastInput.filter(Self.isNative).map { "\(Self.nativePrefix)\($0)#\(generation[$0] ?? 1)" })
    }

    mutating func observe(input: Set<String>, output: Set<String>, at now: Date) {
        for app in input.subtracting(lastInput) {
            // Taking the mic after letting go of the call is the next call.
            if let took = tookMicAt[app], let gone = letGoAt[app], gone >= took {
                generation[app, default: 1] += 1
            }
            tookMicAt[app] = now
        }
        let active = input.union(output)
        seen.formUnion(active)
        for app in seen {
            if active.contains(app) {
                quietSince[app] = nil
            } else {
                let since = quietSince[app] ?? now
                quietSince[app] = since
                if now.timeIntervalSince(since) >= Self.letGoSeconds { letGoAt[app] = since }
            }
        }
        lastInput = input
        lastOutput = output
    }

    /// Whether `app` takes the mic or plays sound at the last tick.
    func isActive(_ app: String) -> Bool {
        seen.contains(app) && quietSince[app] == nil
    }

    /// When `app`'s present quiet stretch (no mic, no sound) began; nil while it takes the mic or plays sound.
    func quietStart(of app: String) -> Date? {
        quietSince[app]
    }

    /// Whether `app` plays sound at the last tick: a call the user joined plays the others, a waiting room does not.
    func isPlaying(_ app: String) -> Bool {
        lastOutput.contains(app)
    }

    /// A native call app's call while it takes the mic or plays sound, numbered as `nativeIdentities` (muted, it is
    /// still that call); nil for a browser, or an app that is quiet.
    func call(of app: String) -> String? {
        guard Self.isNative(app), isActive(app) else { return nil }
        return "\(Self.nativePrefix)\(app)#\(generation[app] ?? 1)"
    }

    /// Whether `app` let go of its call in a quiet stretch that began at or after `since`.
    func letGo(_ app: String, since: Date) -> Bool {
        letGoAt[app].map { $0 >= since } ?? false
    }

    /// A native call app (its own calls are `app:<bundle>#n`), by app key.
    static func isNative(_ app: String) -> Bool {
        SystemAudioCaptureService.alwaysCallBundleIDs.keys.contains { $0.lowercased() == app }
    }
}
