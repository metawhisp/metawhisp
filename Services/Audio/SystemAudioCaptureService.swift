import AppKit
import AVFoundation
import Foundation
import ScreenCaptureKit

/// Captures system audio output using ScreenCaptureKit (macOS 14+).
/// Converts to 16kHz mono Float32 PCM for WhisperKit transcription.
/// Used for meeting recording (Zoom, Meet, Teams, etc.)
@MainActor
final class SystemAudioCaptureService: NSObject, ObservableObject, AudioSource {
    @Published var isRecording = false
    @Published var audioLevel: Float = 0
    /// Physical (un-boosted) RMS of the last buffer — see the mic-side twin in
    /// AudioRecordingService; silence guards must compare against THIS.
    @Published var rawRMSLevel: Float = 0
    @Published var audioBars: [Float] = Array(repeating: 0, count: 24)
    /// Last error — surfaced to UI so user knows why recording failed to start.
    @Published var lastError: String?
    /// Set to true while async setup is in progress so UI can show "starting" state.
    @Published var isStarting = false

    private var samples: [Float] = []
    private let targetSampleRate: Double = 16000
    private var barPhase: Double = 0

    /// The capture this recording runs on, once its attempt has opened it.
    private var stream: SystemAudioStream?
    private let audioQueue = DispatchQueue(label: "com.metawhisp.system-audio", qos: .userInteractive)
    /// AUD-008 — bumped on every start()/stop(). The async setup task captures its
    /// value and bails after each suspension point if it no longer matches, so a
    /// STOP during setup cannot resurrect a recording the user already cancelled.
    private var startGeneration = 0
    /// `AudioSource` — the start generation names the recording.
    var captureSession: Int { startGeneration }

    /// The current attempt's setup. stop() cancels it: the budget giving up on
    /// an attempt, or the meeting ending, ends the Swift side of its setup.
    private var setupTask: Task<Void, Never>?
    /// Setups inside the capture service that have not returned yet, current
    /// or given up. Cancelling a task does not return a call the system never
    /// answers (TASK-59 review): each one left behind holds a task, and once
    /// its capture starts, a stream.
    private(set) var setupsOut = 0
    /// While this many are out, no new setup is started: a meeting asking for
    /// the other side for hours would otherwise leave one more behind every
    /// half minute. Released by any of them returning. Two, not one: a single
    /// call the system dropped does not end system audio for good.
    static let maxSetupsOut = 2
    static let notResponding = "System audio is not responding"

    /// Screen Recording, read and asked for: the system's in the app, a test's
    /// own in tests — so no test can show the prompt or start a real capture.
    var screenRecordingGranted: () -> Bool = { CGPreflightScreenCaptureAccess() }
    var askForScreenRecording: @MainActor (PermissionAsk) async -> Bool = { await PermissionsService.shared.requestScreenRecording($0) }
    /// Opens the capture for one attempt and hands back what it opened: ScreenCaptureKit's stream in the app, a
    /// test's own in tests — so no test captures the screen, and a test can say whether a display is there to
    /// capture. The attempt (`captureSession` when it was asked for) rides with every buffer the capture delivers.
    var openStream: @MainActor (SystemAudioCaptureService, _ attempt: Int) async throws -> SystemAudioStream = {
        service, attempt in
        try await service.setupStream(attempt: attempt, listDisplays: SystemAudioCaptureService.shareableContent,
                                      capture: service.captureAudio(of:into:))
    }

    /// Based on Screen Recording permission — system audio via SCStream needs it.
    var hasPermission: Bool { screenRecordingGranted() }

    /// Screen Recording has no "not answered yet" reading; its prompt comes
    /// with the first start.
    var permissionUndetermined: Bool { false }

    /// Actively request Screen Recording permission (triggers TCC dialog).
    func requestPermission(_ ask: PermissionAsk) async -> Bool {
        await askForScreenRecording(ask)
    }

    /// Samples of leading silence that place a channel starting `seconds`
    /// into a recording at its true offset.
    ///
    /// The buffer is flat and mixing pairs index 0 with index 0, so a channel
    /// that joins late without this would put the other side's voice at the
    /// beginning of the meeting — audio that lies about when it was said. This
    /// is the mic timeline's own answer to an outage (silence placed into the
    /// timeline is the outage's exact length), applied to the other channel.
    nonisolated static func leadingSilenceSamples(seconds: Double, rate: Double) -> Int {
        guard seconds > 0, rate > 0 else { return 0 }
        return Int((seconds * rate).rounded())
    }

    /// Start capturing all system audio.
    /// Synchronously throws only for immediate state errors — actual SCStream setup is async.
    /// - Parameter timelineStart: for a channel joining a meeting already
    ///   running, when the meeting's timeline began on the monotonic clock
    ///   (`MeetingRecorder.micClockStart`), so its samples land where they
    ///   belong; nil for a channel that begins the timeline.
    /// An automatic start (a meeting the calendar or a call window started, a
    /// mid-meeting join) passes no `ask`: without the permission it stays off
    /// with its reason and asks nothing (step-1 review #1). The user's RECORD
    /// passes one.
    func start() throws { try start(joining: nil) }

    /// `AudioSource`'s start; this capture's own errors arrive on its stream (`lastError`), so the report is nil.
    func start(reported: @escaping @MainActor (Error?) -> Void) throws {
        try start()
        Task { @MainActor in reported(nil) }
    }

    func start(joining timelineStart: SuspendingClock.Instant?, ask: PermissionAsk? = nil) throws {
        guard !isRecording, !isStarting else { return }
        guard setupsOut < Self.maxSetupsOut else {
            // Off with its reason, as a start that failed; the meeting stays on
            // the microphone and asks again on its own schedule.
            lastError = Self.notResponding
            NSLog("[SystemAudio] %d earlier setups have not returned — not asking again until one does", setupsOut)
            return
        }
        samples = []   // room is made with the first sound (`deliver`), not for an attempt that may hear none
        placedLeadingSilence = 0
        joiningTimeline = timelineStart
        lastError = nil
        isStarting = true
        startGeneration += 1
        let gen = startGeneration  // AUD-008

        // ScreenCaptureKit setup happens async. If permission is missing,
        // SCShareableContent will either trigger the dialog or throw.
        setupTask = Task { [weak self] in
            guard let self else { return }

            // Pre-flight: if permission is denied, proactively trigger the TCC dialog
            // so user sees WHY the button "did nothing".
            if !self.screenRecordingGranted() {
                if let ask {
                    NSLog("[SystemAudio] No Screen Recording permission — requesting...")
                    _ = await self.askForScreenRecording(ask)
                    guard self.startGeneration == gen else { return }  // AUD-008: stopped during permission prompt
                } else {
                    NSLog("[SystemAudio] No Screen Recording permission — an automatic start does not ask")
                }

                if !self.screenRecordingGranted() {
                    // Keep the popover open — surface error in UI with a clickable hint.
                    // DO NOT auto-open System Settings here: it steals focus and closes
                    // the popover, making the user think "nothing happened".
                    // User can click the error banner to open Settings (see popover strip).
                    self.lastError = "🎥 Screen Recording denied. Click here to open Settings"
                    NSLog("[SystemAudio] Screen Recording still denied after the request — system audio not captured; user shown the click-to-open-Settings banner")
                    self.isStarting = false
                    return
                }
            }

            do {
                let opened: SystemAudioStream
                self.setupsOut += 1
                do {
                    opened = try await self.openStream(self, gen)
                } catch {
                    self.setupsOut -= 1
                    throw error
                }
                guard self.startGeneration == gen else {
                    // AUD-008 — stopped during setup. What this attempt opened
                    // is its own to stop; the stream the service holds may be
                    // a newer attempt's, recording (TASK-59 review). Its place
                    // under the ceiling comes back only once that stop returns:
                    // given back first, streams whose stop never returned piled
                    // up past the ceiling (release review RC-2).
                    try? await opened.stopCapture()
                    self.setupsOut -= 1
                    return
                }
                self.setupsOut -= 1
                self.stream = opened
                self.isRecording = true
                self.isStarting = false
                NSLog("[SystemAudio] ✅ Capture started via ScreenCaptureKit")
            } catch is CancellationError {
                // Our own `stop()` bumped the generation while the stream was
                // still being built, and the setup noticed. That is an abort,
                // not a system failure — reporting it as one put
                // "System audio failed: … CancellationError" in front of the
                // owner for a meeting the app itself had just abandoned
                // (2026-09-16 12:00).
                //
                // A retired attempt's answer touches nothing: "starting" and
                // the error belong to the attempt after it, and clearing them
                // made the recorder stop that one as failed (TASK-59 review).
                guard self.startGeneration == gen else { return }
                self.isStarting = false
                NSLog("[SystemAudio] setup cancelled — stopped while starting")
            } catch {
                guard self.startGeneration == gen else {
                    NSLog("[SystemAudio] an attempt given up earlier failed late: %@", error.localizedDescription)
                    return
                }
                self.lastError = "System audio failed: \(error.localizedDescription)"
                self.isStarting = false
                NSLog("[SystemAudio] ❌ Failed to start: %@", error.localizedDescription)
            }
        }
    }

    /// Silence placed at the front of the buffer so a late-joining channel
    /// sits at its true offset. A reader that consumes the buffer live starts
    /// past it — the padding is history, not something just heard.
    private(set) var placedLeadingSilence = 0

    /// The meeting's timeline start for a channel that is joining it, until
    /// its first buffer is placed.
    private var joiningTimeline: SuspendingClock.Instant?

    /// One buffer of the other side, resampled, taken off the stream at
    /// `capturedAt` — on the audio queue, before the main-actor hop that can
    /// run late, as the mic's tap does.
    ///
    /// The first buffer of a channel joining a running meeting is placed at
    /// that instant on the meeting's timeline: the silence of everything it
    /// missed goes in front of it, measured to when its audio arrived, not to
    /// when it was asked for — ScreenCaptureKit answers in a tenth of a
    /// second or in several, more just after the displays wake — and on the
    /// monotonic clock the microphone's timeline runs on, which does not
    /// count a sleep. An attempt that never delivers places nothing, so a
    /// meeting asking for the channel every thirty seconds does not build
    /// and throw away its whole length in zeros each time.
    ///
    /// `attempt` names the attempt whose stream heard it. A buffer from an
    /// attempt that is no longer current — one given up for its budget, or
    /// the last meeting's — places nothing, adds nothing and moves no meter:
    /// arriving first, it took the current attempt's place on the timeline
    /// (TASK-59 review). The mic's tap drops a retired bind's buffers the
    /// same way. Returns whether the buffer was taken.
    @discardableResult
    func deliver(_ resampled: [Float], capturedAt: SuspendingClock.Instant, attempt: Int) -> Bool {
        guard attempt == startGeneration else { return false }
        let placing = joiningTimeline
        joiningTimeline = nil
        let seconds = placing.map { (capturedAt - $0).seconds } ?? 0
        let lead = Self.leadingSilenceSamples(seconds: seconds, rate: targetSampleRate)
        if samples.isEmpty {
            // ~5 min past the first sound. An attempt asked for every half
            // minute while no display answers used to reserve this up front,
            // 19 MB each time, for audio it never got (TASK-59 review).
            samples.reserveCapacity(lead + resampled.count + Int(targetSampleRate) * 300)
        }
        if placing != nil {
            samples.append(contentsOf: repeatElement(0, count: lead))
            placedLeadingSilence = lead
            NSLog("[SystemAudio] joined %.1fs into the recording — %d samples of leading silence placed",
                  seconds, lead)
        }
        samples.append(contentsOf: resampled)
        return true
    }

    /// ITER-019 — total samples accumulated so far.
    var currentSampleCount: Int { samples.count }
    /// What the buffer holds room for: nothing until the channel's first sound.
    var reservedSamples: Int { samples.capacity }

    /// ITER-019 — non-destructive read of samples accumulated since `from`.
    /// Final `stop()` still returns the full recording.
    func peekSamples(from index: Int) -> [Float] {
        guard index < samples.count else { return [] }
        let safeStart = max(0, index)
        return Array(samples[safeStart..<samples.count])
    }

    /// ITER-076 P2 — non-destructive read of a bounded window: the samples
    /// `[from, from + count)`, clamped to what the buffer holds. The live
    /// hints read one utterance at a time and must not copy the whole tail of
    /// the meeting behind it. Same isolation as `peekSamples(from:)`.
    func peekSamples(from index: Int, count: Int) -> [Float] {
        SampleWindow.slice(samples, from: index, count: count)
    }

    /// Stop capturing and return collected PCM samples.
    func stop() -> [Float] {
        startGeneration += 1  // AUD-008: invalidate any in-flight start
        setupTask?.cancel()
        setupTask = nil
        isStarting = false
        // The capture is stopped by name. A task told to stop "the stream"
        // ran after the line below had cleared it, stopped nothing, and the
        // capture went on after the meeting (TASK-59 review).
        if let running = stream {
            Task { try? await running.stopCapture() }
        }
        stream = nil         // TR-9/TR-10: drops the per-capture resampler with it
        joiningTimeline = nil
        isRecording = false
        audioLevel = 0
        rawRMSLevel = 0
        audioBars = Array(repeating: 0, count: 24)

        let result = samples
        samples = []
        NSLog("[SystemAudio] Stopped, %d samples collected", result.count)
        return result
    }

    // MARK: - ScreenCaptureKit Setup

    /// The displays ScreenCaptureKit lists right now, and how many windows.
    private nonisolated static func shareableContent() async throws -> (displays: [SCDisplay], windows: Int) {
        let content = try await SCShareableContent.current
        return (content.displays, content.windows.count)
    }

    /// One attempt's setup: finds a display to capture (`listDisplays`), and
    /// starts the capture of its audio into an output whose every buffer
    /// carries the attempt (`capture`). ScreenCaptureKit's two steps in the
    /// app; a test lists displays of its own and starts nothing, so this
    /// function itself runs in tests.
    func setupStream<Display>(attempt: Int,
                              listDisplays: () async throws -> (displays: [Display], windows: Int),
                              capture: (Display, AudioStreamOutput) async throws -> SystemAudioStream)
        async throws -> SystemAudioStream {
        // ITER-050 B3.6 — `SCShareableContent` transiently reports ZERO
        // displays (display waking / SCK daemon hiccup); the log shows the
        // very next attempt minutes later succeeding. Retry briefly before
        // declaring failure so a one-off hiccup doesn't kill the recording.
        // A genuinely headless session still fails honestly after ~1.6s.
        // AUD-008: re-check the generation after every suspension point so a
        // stop() during the retry window cancels instead of resurrecting a
        // stream nobody owns.
        // Five seconds of total silence in the log is what the owner's three
        // failed auto-starts looked like from outside (2026-09-15 08:30,
        // 2026-09-16 08:30 and 12:00): the recorder's budget expired and
        // nothing said which step had not returned. Every step says how long
        // it took now — counts and durations only, never content.
        let t0 = Date()
        var content = try await listDisplays()
        // The display query's own count, not the attempt: named `attempt`,
        // it shadowed the parameter and every buffer of the capture carried
        // it — "attempt 1" on a rejoin of generation 3, whose every buffer
        // was then dropped (TASK-59 re-review).
        var displayQuery = 1
        while content.displays.isEmpty && displayQuery < 5 {
            guard startGeneration == attempt else { throw CancellationError() }
            NSLog("[SystemAudio] shareable content has no displays (query %d, %.0f ms) — retrying",
                  displayQuery, Date().timeIntervalSince(t0) * 1000)
            try await Task.sleep(for: .milliseconds(400))
            content = try await listDisplays()
            displayQuery += 1
        }
        NSLog("[SystemAudio] shareable content: %d displays, %d windows (%.0f ms, query %d)",
              content.displays.count, content.windows,
              Date().timeIntervalSince(t0) * 1000, displayQuery)
        guard startGeneration == attempt else { throw CancellationError() }
        guard let display = content.displays.first else {
            throw CaptureError.noDisplay
        }

        // Create output handler. TR-9/TR-10: the resampler is OWNED by the output
        // and only ever touched inside its `stream(...)` callback (the SCStream
        // sample-handler queue), so it never races with MainActor start()/stop().
        // Created here, before startCapture establishes the happens-before for the
        // first callback; a fresh one per capture = clean filter state per meeting.
        let output = AudioStreamOutput(resampler: StreamingResampler(outputRate: targetSampleRate)) { [weak self, attempt] sampleBuffer, resampler in
            self?.processSampleBuffer(sampleBuffer, resampler: resampler, attempt: attempt)
        }

        let beforeCapture = Date()
        let started = try await capture(display, output)
        NSLog("[SystemAudio] stream capture started (%.0f ms for startCapture, %.0f ms total)",
              Date().timeIntervalSince(beforeCapture) * 1000, Date().timeIntervalSince(t0) * 1000)
        return started
    }

    /// ScreenCaptureKit's capture of `display`'s audio into `output`.
    private func captureAudio(of display: SCDisplay, into output: AudioStreamOutput) async throws -> SystemAudioStream {
        // Filter: capture entire display but we only want audio
        let filter = SCContentFilter(display: display, excludingWindows: [])

        let config = SCStreamConfiguration()
        // We only want audio — minimize video capture
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1) // 1 FPS minimum
        config.capturesAudio = true
        config.sampleRate = 48000 // Capture at high quality, resample later
        config.channelCount = 2
        // Exclude MetaWhisp's own audio to avoid feedback
        config.excludesCurrentProcessAudio = true

        let newStream = SCStream(filter: filter, configuration: config, delegate: nil)
        try newStream.addStreamOutput(output, type: .audio, sampleHandlerQueue: audioQueue)
        try await newStream.startCapture()
        return ScreenCaptureAudioStream(stream: newStream, output: output)
    }

    // MARK: - Audio Processing

    private func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, resampler: StreamingResampler, attempt: Int) {
        let capturedAt = SuspendingClock.now
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        guard length > 0 else { return }

        var dataPointer: UnsafeMutablePointer<Int8>?
        var lengthAtOffset: Int = 0
        let status = CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset, totalLengthOut: nil, dataPointerOut: &dataPointer)
        guard status == noErr, let data = dataPointer else { return }

        // Get format description
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else { return }

        let sampleRate = asbd.pointee.mSampleRate
        let channelCount = Int(asbd.pointee.mChannelsPerFrame)
        let bitsPerChannel = asbd.pointee.mBitsPerChannel
        let isFloat = (asbd.pointee.mFormatFlags & kAudioFormatFlagIsFloat) != 0

        let frameCount: Int
        if isFloat && bitsPerChannel == 32 {
            frameCount = length / (MemoryLayout<Float>.size * channelCount)
        } else if bitsPerChannel == 16 {
            frameCount = length / (MemoryLayout<Int16>.size * channelCount)
        } else {
            return // Unsupported format
        }

        guard frameCount > 0 else { return }

        // Convert to mono Float32
        var mono = [Float](repeating: 0, count: frameCount)

        if isFloat && bitsPerChannel == 32 {
            let floatPtr = UnsafeRawPointer(data).bindMemory(to: Float.self, capacity: frameCount * channelCount)
            if channelCount == 1 {
                mono = Array(UnsafeBufferPointer(start: floatPtr, count: frameCount))
            } else {
                for i in 0..<frameCount {
                    var sum: Float = 0
                    for ch in 0..<channelCount {
                        sum += floatPtr[i * channelCount + ch]
                    }
                    mono[i] = sum / Float(channelCount)
                }
            }
        } else if bitsPerChannel == 16 {
            let int16Ptr = UnsafeRawPointer(data).bindMemory(to: Int16.self, capacity: frameCount * channelCount)
            for i in 0..<frameCount {
                var sum: Float = 0
                for ch in 0..<channelCount {
                    sum += Float(int16Ptr[i * channelCount + ch]) / 32768.0
                }
                mono[i] = sum / Float(channelCount)
            }
        }

        // Calculate level
        var sumSq: Float = 0
        for s in mono { sumSq += s * s }
        let rms = sqrtf(sumSq / Float(mono.count))
        let level = sqrtf(min(rms * 12.0, 1.0))

        // TR-9: resample 48→16 kHz via AVAudioConverter (same mechanism as the
        // mic path) — proper anti-aliasing low-pass instead of bare linear
        // interpolation, which folded everything above 8 kHz into the speech
        // band and degraded the "Them" stream. TR-10: the per-capture converter
        // carries the fractional source position across buffers, so no samples
        // are lost at buffer boundaries (the old `Int(frameCount * ratio)`
        // truncated every buffer and drifted mic/system sync on long calls).
        let resampled = resampler.resample(mono, from: sampleRate)
        guard !resampled.isEmpty else { return }

        Task { @MainActor in
            guard self.deliver(resampled, capturedAt: capturedAt, attempt: attempt) else { return }
            self.audioLevel = level
            self.rawRMSLevel = rms
            self.updateBars(level: level)
        }
    }

    private func updateBars(level: Float) {
        barPhase += 0.12
        let count = 24
        let mid = count / 2
        for i in 0..<count {
            let distFromCenter = abs(i - mid)
            let normalizedDist = Double(distFromCenter) / Double(mid)
            let f1 = sin(barPhase * 1.0 + Double(i) * 0.5) * 0.4
            let f2 = sin(barPhase * 2.3 + Double(i) * 0.8) * 0.25
            let f3 = sin(barPhase * 3.7 + Double(i) * 1.2) * 0.15
            let variation = 0.5 + f1 + f2 + f3
            let envelope = 1.0 - normalizedDist * 0.65
            let raw = Double(level) * variation * envelope
            audioBars[i] = Float(max(0.03, min(1.0, raw)))
        }
    }

    // MARK: - Meeting Detection

    /// Apps treated as call-only (bundle match alone fires call detection).
    /// Includes Zoom + Teams since user reported strict title-matching kept
    /// missing real calls (titles like "User's Personal Meeting Room" or
    /// "Waiting for host" don't contain "Zoom Meeting"). Trade-off: clicking
    /// the Zoom Workplace home window in idle state still fires a 5s
    /// countdown — false positive, user can dismiss. Better than missing
    /// real calls.
    static let alwaysCallBundleIDs: [String: String] = [
        "com.apple.FaceTime": "FaceTime",
        "com.webex.meetingmanager": "Webex",
        "com.webex.meetings": "Webex",
        "com.logmein.gotomeeting": "GoTo Meeting",
        "us.zoom.xos": "Zoom",
        "com.microsoft.teams2": "Teams",
        "com.microsoft.teams": "Teams",
    ]

    /// Chat-first apps where call mode is optional and rarely the default.
    /// Title indicator REQUIRED — clicking Slack tab while typing in a thread
    /// shouldn't trigger a recording countdown. Adjusted scope down from
    /// Phase A: Zoom/Teams moved back to always-call after user hit
    /// missed-call cases.
    private static let dualModeCallBundleIDs: [String: [String]] = [
        // Slack: huddle adds "Huddle" to the title.
        "com.tinyspeck.slackmacgap":   ["Huddle"],
        // Discord: voice call shows "Voice Connected" / "Voice Call".
        "com.discord.Discord":         ["Voice Connected", "Voice Call"],
    ]

    /// Window-title keywords that indicate an active video call (matched case-insensitive).
    /// Observed title formats (2026-04-21 missed a Meet call because we required "Google Meet"
    /// but Chrome shows "Meet – <name>..."):
    ///   Chrome in-meeting:  "Meet – Standup A..."        (em-dash)
    ///   Chrome pre-join:    "Meet - Google Chrome - <profile>"     (hyphen, tab title just "Meet")
    ///   Chrome direct URL:  "<name> - Google Meet" / "meet.google.com/..."
    ///   Arc:                "gpq-mmkq-iaz" (room code only)
    private static let callTitleKeywords: [(keyword: String, name: String)] = [
        ("meet.google.com", "Google Meet"),
        ("Google Meet", "Google Meet"),
        ("Meet – ", "Google Meet"),        // Chrome in-meeting (em-dash, Google's own format)
        ("Meet - Google Chrome", "Google Meet"),  // Chrome pre-join (tab title "Meet" + chrome suffix)
        ("Teams - Microsoft", "Teams"),
        ("Microsoft Teams", "Teams"),
        ("Zoom Meeting", "Zoom"),
    ]

    /// Arc (and some Chrome setups) show only the Google Meet room code in the window title
    /// (format `xxx-yyyy-zzz` — lowercase, 3-{3,4}-3 dashes). Word-boundary match so we catch
    /// both Arc (title == code) AND Chrome (title == `code - Google Chrome - profile`).
    /// The old `^...$` anchoring missed Chrome because of the trailing chrome suffix.
    static let meetRoomCodeRegex: NSRegularExpression = {
        // swiftlint:disable:next force_try — literal pattern, cannot fail at runtime.
        try! NSRegularExpression(pattern: #"\b[a-z]{3}-[a-z]{3,4}-[a-z]{3}\b"#)
    }()

    /// Detect if a video call app is currently running (legacy — whole system scan).
    /// Only checks `alwaysCallBundleIDs` (FaceTime / Webex / GoToMeeting) since
    /// dual-mode apps need title verification that this entry point can't do.
    static func detectActiveMeetingApp() -> String? {
        for app in NSWorkspace.shared.runningApplications {
            if let bundleID = app.bundleIdentifier, let name = alwaysCallBundleIDs[bundleID] {
                return name
            }
        }
        return nil
    }

    /// Detect call context from the **currently-frontmost** app + its window title.
    /// Returns display name ("Google Meet", "Zoom", …) or nil if no call is active.
    ///
    /// Two-tier resolution (2026-04-29 strict-mode):
    /// 1. `alwaysCallBundleIDs` — FaceTime/Webex/GoToMeeting are call-only apps,
    ///    bundle match alone is enough.
    /// 2. `dualModeCallBundleIDs` — Zoom/Teams/Slack/Discord are chat-and-call
    ///    apps. Window title MUST contain a call-indicator substring; otherwise
    ///    the user is just browsing the app and we return nil.
    /// 3. Browser bundles → scan title for "Google Meet" / "Teams" / "Zoom Meeting".
    ///
    /// Implements spec://iterations/ITER-002-call-detection#detection
    ///
    /// TASK-28 — `pageURL` is the address of the page in the browser window's front tab, when it could be read
    /// (`BrowserTabAddress`). A browser's window title is its own: Dia writes "<Space>: <cut tab title>", so a Meet
    /// call there showed "<Space>: Meet - abc-d…" and was never seen (owner, 2026-12-01). On Meet's own host the
    /// address decides — a room is a call, any other Meet page is not; on any other site the title rules apply.
    static func detectCallContext(bundleID: String, appName: String, windowTitle: String, pageURL: URL?) -> String? {
        // Tier 1: always-call apps.
        if let name = alwaysCallBundleIDs[bundleID] { return name }

        // Tier 2: dual-mode apps — require call indicator in title.
        if let titleKeywords = dualModeCallBundleIDs[bundleID] {
            for kw in titleKeywords where windowTitle.localizedCaseInsensitiveContains(kw) {
                // Display name = first word of bundle's family. Reuse the
                // browser-title map's display names for consistency.
                if bundleID.hasPrefix("us.zoom") { return "Zoom" }
                if bundleID.hasPrefix("com.microsoft.teams") { return "Teams" }
                if bundleID.hasPrefix("com.tinyspeck.slack") { return "Slack" }
                if bundleID.hasPrefix("com.discord") { return "Discord" }
                return appName
            }
            // Bundle matched but title didn't — user is browsing the app, not in a call.
            return nil
        }

        // Browser: the tab's address first, where it names a call service's own host; then the window title.
        if BrowserIdentity.isBrowser(bundleID) {
            if let pageURL, let host = pageURL.host?.lowercased(), host == "meet.google.com" {
                return isMeetRoom(pageURL) ? "Google Meet" : nil
            }
            for (kw, name) in callTitleKeywords where windowTitle.localizedCaseInsensitiveContains(kw) {
                return name
            }
            // Fallback: Arc & some Chrome builds show only the Google Meet room code
            // (xxx-yyyy-zzz) without any "Google Meet" suffix. Regex-match it.
            let trimmed = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            if meetRoomCodeRegex.firstMatch(in: trimmed, range: range) != nil {
                return "Google Meet"
            }
        }
        return nil
    }

    /// A Meet room's address: one path segment that is a room code, as `xxx-yyyy-zzz`; the start page, "/new",
    /// "/landing" and anything deeper are not a room.
    static func isMeetRoom(_ url: URL) -> Bool {
        let parts = url.path.lowercased().split(separator: "/")
        guard parts.count == 1 else { return false }
        let code = String(parts[0])
        let range = NSRange(code.startIndex..., in: code)
        return meetRoomPathRegex.firstMatch(in: code, range: range) != nil
    }

    private static let meetRoomPathRegex: NSRegularExpression = {
        // swiftlint:disable:next force_try — literal pattern, cannot fail at runtime.
        try! NSRegularExpression(pattern: #"^[a-z]{3}-[a-z]{3,4}-[a-z]{3}$"#)
    }()

    // MARK: - Errors

    enum CaptureError: LocalizedError {
        case noDisplay

        var errorDescription: String? {
            switch self {
            case .noDisplay: "No display found for system audio capture"
            }
        }
    }
}

// MARK: - The capture

/// A capture of the system's audio that an attempt opened, as the service holds it.
@MainActor
protocol SystemAudioStream: AnyObject {
    func stopCapture() async throws
}

/// ScreenCaptureKit's stream, with the output that receives its buffers. TR-9/TR-10: the output owns the
/// per-capture resampler, so dropping this drops it.
@MainActor
private final class ScreenCaptureAudioStream: SystemAudioStream {
    let stream: SCStream
    let output: AudioStreamOutput

    init(stream: SCStream, output: AudioStreamOutput) {
        self.stream = stream
        self.output = output
    }

    func stopCapture() async throws { try await stream.stopCapture() }
}

// MARK: - SCStreamOutput Handler

/// Wraps the SCStreamOutput protocol to forward audio buffers via closure.
final class AudioStreamOutput: NSObject, SCStreamOutput {
    private let handler: (CMSampleBuffer, StreamingResampler) -> Void
    /// TR-9/TR-10 — owned here, passed to `handler` and used ONLY inside
    /// `stream(...)` (the sample-handler queue), so it never crosses threads.
    private let resampler: StreamingResampler

    init(resampler: StreamingResampler, handler: @escaping (CMSampleBuffer, StreamingResampler) -> Void) {
        self.resampler = resampler
        self.handler = handler
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio else { return }
        received(sampleBuffer)
    }

    /// One audio buffer of the capture, as the stream hands it over.
    func received(_ sampleBuffer: CMSampleBuffer) {
        handler(sampleBuffer, resampler)
    }
}
