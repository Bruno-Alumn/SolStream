import Foundation
import AppKit
import SolStreamLogging
import VideoDecoder
import MediaSession
import AgentChannel
import AudioRenderer

/// One SMT/1 session, feeding any number of windows.
///
/// This is what makes multiple application windows affordable. The host encodes
/// one picture of the capture display, and every window draws a different
/// sub-rectangle of the same decoded frame — so a second window costs a draw,
/// not a decoder.
///
/// What changed underneath it: there is no Sunshine, no PIN, no certificate, no
/// RTSP and no Reed-Solomon FEC. `AgentConnection.openMediaSession` agreed a key
/// on the channel that had already authenticated both ends, and everything below
/// is a UDP socket carrying AES-256-GCM.
final class StreamSession {
    let host: String
    /// The IPv4 address the agent's connection reached, which the stream goes to.
    private let reachedAddress: String?

    /// The full streamed canvas, in pixels. Windows express their crops in it.
    let canvasSize: CGSize

    private let media: MediaClient
    private var decoder: VideoDecoder?

    /// Strong on purpose.
    ///
    /// This was an `NSHashTable.weakObjects()` so closed windows would drop out
    /// by themselves, and that crashed: `allObjects` on a weak NSHashTable can
    /// hand back an object that is already being deallocated, because zeroing the
    /// weak entry is not atomic with reading the table. The decode callback runs
    /// on a VideoToolbox thread while a window deallocates on the main thread, so
    /// the returned array retained a freed view and the process died in
    /// objc_release the next time the pool drained. Windows always detach in
    /// windowWillClose, so explicit removal is both sufficient and predictable.
    private var sinks: [MetalView] = []
    private let sinkLock = NSLock()

    private var isRunning = false
    /// Guarded by `audioLock`. The audio callback runs on MediaClient's receive
    /// thread and the main thread stores over this in `start()` and `stop()`,
    /// and a strong stored property is not a word: loading one retains, storing
    /// one releases the value that was there. A reader racing the store in
    /// `stop()` can retain a renderer whose count is already on its way to zero
    /// and then play into freed memory. The same hazard `pointerStats` below
    /// describes, on the object with a live CoreAudio unit inside it.
    private var audioRenderer: AudioRenderer?
    /// Whether the sound output may stop while there is nothing to play; see
    /// `AudioRenderer.mayRest`. Main thread only.
    var soundMayRest = false {
        didSet {
            audioLock.lock()
            let renderer = audioRenderer
            audioLock.unlock()
            renderer?.mayRest = soundMayRest
        }
    }
    private let audioLock = NSLock()
    /// Whether the host was asked for its speakers at all. Kept from the config
    /// because `start()` is where the renderer is built, and building one for a
    /// session that asked for no audio takes the output device to play nothing.
    private let wantsAudio: Bool
    /// Pushes volume, mute and buffering into the live renderer. Main thread
    /// only. A block observer is held by NotificationCenter until removed, so
    /// it is removed wherever the renderer is let go.
    private var settingsObserver: NSObjectProtocol?

    /// Supplied by the focused window so the stats line can report input.
    ///
    /// Private, and written only through `setPointerStats`, because the reader
    /// takes `sinkLock` and the writer used not to. A closure is two words — a
    /// function pointer and a context — and storing one retains the incoming
    /// context while releasing the outgoing one; a concurrent read can retain a
    /// context that is being released to zero.
    private var pointerStats: (() -> (Int, Int, UInt64))?

    func setPointerStats(_ block: (() -> (Int, Int, UInt64))?) {
        sinkLock.lock()
        pointerStats = block
        sinkLock.unlock()
    }

    /// Guarded by `frameCountLock`, and read through `audioPacketsPlayed`.
    ///
    /// It was a plain `private(set)` incremented on MediaClient's receive thread
    /// two hundred times a second and read by `stop()` on the main thread. A
    /// 64-bit read racing a 64-bit write is undefined in the language whatever
    /// arm64 does with the instruction, and the only consumer is one log line at
    /// the end of the session — so the lock costs nothing and the race bought
    /// nothing.
    private var audioFramesPlayedStorage: UInt64 = 0

    var audioFramesPlayed: UInt64 {
        frameCountLock.lock()
        defer { frameCountLock.unlock() }
        return audioFramesPlayedStorage
    }

    /// Whether a sound packet has been played yet, so the first one can say
    /// in the log what the host is really sending. Guarded by
    /// `frameCountLock`, written on the receive thread like the count beside it.
    private var playedAudio = false

    /// What the Mac asked the host for, for that log line.
    private let requestedAudio: AudioEncoding

    /// The Mac asked for compressed sound and the host said it will send PCM:
    /// a host that predates the choice ignores it. Fixed for the session, and
    /// taken from the host's answer rather than from the Settings, which may
    /// already hold the next quality while this session is still the old one.
    let hostIgnoresSoundQuality: Bool

    static func hostIgnoresSoundQuality(asked config: StreamConfig,
                                        answered codec: AudioEncoding.Codec) -> Bool {
        config.audio && config.audioEncoding.codec != .pcm && codec == .pcm
    }

    /// The Mac asked for the streamed apps' sound alone and the host said, in
    /// so many words, that it will send the whole PC's, which a Windows older
    /// than build 20348 does whatever it is asked. A host that predates the
    /// choice says nothing, and its Windows may well manage. Fixed for the
    /// session, as the answer is.
    let hostSendsWholePC: Bool

    /// Sound packets in order, once each; the receive thread's alone.
    private var audioSequencer = AudioSequencer()
    /// Logged once per session on unsupported audio format; receive thread only.
    private var warnedUnsupportedAudioFormat = false

    /// The renderer plays 48 kHz stereo; anything else would pitch-shift or
    /// mis-interleave channels.
    static func isSupportedAudioFormat(channels: Int, sampleRate: UInt32) -> Bool {
        channels == 2 && sampleRate == 48_000
    }

    /// Why this Mac cannot play the sound, while it cannot.
    var soundUnavailable: String? {
        audioLock.lock()
        let renderer = audioRenderer
        audioLock.unlock()
        return renderer?.failure
    }

    /// The UDP port the stream runs on, as the host gave it; for saying which
    /// one to look at when nothing arrives.
    let mediaPort: UInt16

    /// Whether anything from the host has arrived on that port this session.
    var hasHeardHost: Bool { media.hasHeardHost }

    /// Whether nothing at all has come from the host for a while; see
    /// `LivenessWatch.silence`.
    var isSilent: Bool { media.silentFor >= LivenessWatch.silence }

    /// Whether the session ended because the host, heard until then, said
    /// nothing more. Main thread only.
    private(set) var wentSilent = false

    /// Whether the PC's sound has been above silence in the last two seconds:
    /// what "Playing from the PC" means.
    var soundIsAudible: Bool {
        audioLock.lock()
        let renderer = audioRenderer
        audioLock.unlock()
        return renderer?.wasAudible(within: 2) ?? false
    }

    static func hostSendsWholePC(asked config: StreamConfig, answered source: AudioSource,
                                 stated: Bool) -> Bool {
        config.audio && config.audioSource == .apps && stated && source == .system
    }

    /// The host said it takes keys by position, so the PC's own keyboard
    /// layout decides what they type. Fixed for the session, as the host's
    /// answer is; a host that predates it is sent keys by virtual key.
    let hostTakesScanCodes: Bool
    /// The host can be asked for fewer pictures while none are seen; see
    /// `HiddenRate`.
    let hostTakesRateCap: Bool
    /// The host types the character this Mac's layout made for a key, sent
    /// with it, so a Spanish Mac types Spanish on a US PC. See InputCapture.
    let hostTakesKeyCharacters: Bool
    /// The host presses a shortcut's key by the letter it is on this Mac, so
    /// a French Mac's ⌘A is Ctrl+A on a US PC. See InputCapture.
    let hostTakesShortcutLetters: Bool
    /// What to tell the person when SolStream on the PC is older than this
    /// Mac's, or nil when it is not. See `outdatedHostNote`.
    let outdatedHostNote: String?

    var onPhase: ((StreamPhase) -> Void)?

    /// What the watchdog has to say about the picture.
    enum Liveness: Equatable {
        /// Frames stopped; the host has been asked for a fresh keyframe.
        case stalled(seconds: Int)
        /// Asked repeatedly and nothing came back. Only a reconnect will help.
        case lost
        /// Frames again.
        case live
    }

    var onLiveness: ((Liveness) -> Void)?

    /// What the PC says is wrong at its end, whenever that changes. On main.
    var onHostConditions: ((HostConditions) -> Void)?

    /// The PC let go of what was held here; see `MediaClient`. On main.
    var onHostLetGo: (() -> Void)?

    // MARK: - Watchdog

    /// Pictures the decoder has produced. Guarded by `frameCountLock`.
    private var framesDelivered: UInt64 = 0
    private let frameCountLock = NSLock()
    private var watchdog: DispatchSourceTimer?
    /// Only ever touched by the watchdog's timer, which runs one event at a
    /// time; made fresh as the watchdog starts.
    private var liveness = LivenessWatch(startedAt: awakeNow())

    /// A clock that stands still while the Mac sleeps, as the media client's
    /// does. By the time of day, the first look after a night was of a stream
    /// stalled for eight hours: lost at once, or "No picture for 28798s".
    static func awakeNow(uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Date {
        Date(timeIntervalSinceReferenceDate: uptime)
    }

    private var counters = MediaCounters()
    private let counterLock = NSLock()

    /// Pictures the decoder has produced: what the windows can show, which
    /// is not what has arrived while frames wait on a keyframe.
    var framesDecoded: UInt64 {
        frameCountLock.lock()
        defer { frameCountLock.unlock() }
        return framesDelivered
    }

    /// Keyframes given to the decoder. Not what has arrived: pictures after a
    /// lost keyframe are whole, and never reach it.
    var keyframesTried: UInt64 {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return keyframesTaken
    }

    var videoCodec: VideoCodec { media.videoCodec }

    var mediaCounters: MediaCounters {
        counterLock.lock()
        defer { counterLock.unlock() }
        return counters
    }

    /// Whether Try Again opens the same app again: true for an app, which the
    /// app delegate can name; false for a whole display, where it goes back to
    /// the app list. Set by whoever made the session, on the main thread.
    var retryReopensApp = false

    init(host: String, config: StreamConfig, session: AgentConnection.MediaSession) {
        self.host = host
        self.canvasSize = CGSize(width: config.width, height: config.height)
        self.wantsAudio = config.audio
        self.requestedAudio = config.audioEncoding
        self.hostIgnoresSoundQuality = Self.hostIgnoresSoundQuality(asked: config,
                                                                    answered: session.audioCodec)
        self.hostSendsWholePC = Self.hostSendsWholePC(asked: config, answered: session.audioSource,
                                                      stated: session.audioSourceStated)
        self.hostTakesScanCodes = session.takesScanCodes
        self.hostTakesRateCap = session.takesRateCap
        self.hostTakesKeyCharacters = session.takesScanCodes && session.takesKeyCharacters
        self.hostTakesShortcutLetters = session.takesScanCodes && session.takesKeyCharacters
            && session.takesShortcutLetters
        self.outdatedHostNote = Self.outdatedHostNote(
            hostVersion: session.hostVersion,
            macVersion: Updater.bundleVersion(.main))
        if let note = outdatedHostNote { Log.info("[app] \(note)") }
        // Said once a session, because it decides what every key types and
        // nothing on screen shows which way they are going.
        Log.info("[input] keys go to \(host) "
                 + (session.takesScanCodes && session.takesKeyCharacters
                    ? "by position with this Mac's character, so this Mac's layout decides what they type"
                      + (session.takesShortcutLetters ? " and which letter a shortcut is" : "")
                    : session.takesScanCodes ? "by position, so the PC's layout decides what they type"
                                             : "by US-layout name; it predates sending them by position"))
        // The address the agent's connection reached, when there is one: see
        // `MediaSession.address`.
        self.reachedAddress = session.address
        self.mediaPort = session.port
        self.media = MediaClient(keys: session.keys, host: session.address ?? host,
                                 port: session.port,
                                 videoCodec: session.videoCodec,
                                 resendsVideo: session.resendsVideo)
        if !session.resendsVideo {
            Log.info("[session] \(host) predates sending lost video again; a lost packet "
                     + "costs a keyframe")
        }

        // One decoder, fanned out to every attached window. Each window carries
        // its own sourceRect, so they all read the same CVPixelBuffer and draw
        // different regions of it.
        let decoder = VideoDecoder(codec: session.videoCodec) { [weak self] pixelBuffer in
            guard let self else { return }
            self.frameCountLock.lock()
            self.framesDelivered &+= 1
            let first = self.framesDelivered == 1
            self.frameCountLock.unlock()
            // Live when a picture has been DECODED. It was when one was handed
            // to the decoder, and at the start of a session that was a P-frame
            // the decoder could do nothing with: "Waiting for video" went, and
            // the recovery count was reset, over a black window. If the
            // keyframe that would have fixed it never decoded either, nothing
            // ever said so.
            if first {
                DispatchQueue.main.async { self.onPhase?(.streaming) }
            }
            self.sinkLock.lock()
            let views = self.sinks
            self.sinkLock.unlock()
            for view in views {
                view.displayFrame(pixelBuffer)
            }
        }
        self.decoder = decoder

        // Decoded on a queue of its own, not on the receive thread, which
        // carries the sound too: a decoder rebuild -- 8-11 ms, longer after a
        // wake -- or a decode waiting on a full hardware queue held up every
        // sound packet behind it, and the 25 ms cushion of low-latency sound
        // clicked. In order, since every frame builds on the one before.
        media.onVideo = { [weak self] annexB, isIdr in
            self?.enqueueVideo(annexB, isIdr: isIdr)
        }
        media.onAudio = { [weak self] packet in
            guard let self else { return }
            // Copied out under the lock and played outside it: the copy is what
            // keeps the renderer alive for the length of the call, and holding
            // a lock across playAudio would put the receive thread and the main
            // thread's stop() in each other's way two hundred times a second.
            self.audioLock.lock()
            let renderer = self.audioRenderer
            self.audioLock.unlock()
            guard let renderer else { return }
            guard Self.isSupportedAudioFormat(channels: packet.channels,
                                              sampleRate: packet.sampleRate) else {
                if !self.warnedUnsupportedAudioFormat {
                    self.warnedUnsupportedAudioFormat = true
                    Log.error("[audio] dropping unsupported audio format: "
                              + "\(packet.channels) ch @ \(packet.sampleRate) Hz")
                }
                return
            }
            // In order, once each, with silence for what was lost; see
            // AudioSequencer. The receive thread is its only user.
            switch self.audioSequencer.admit(packet.sequence) {
            case .drop: return
            case .play(let missing): renderer.fillGap(packets: missing)
            }
            // By the packet's own format, never by what was asked for: a host
            // that predates Opus sends PCM whatever it is asked.
            switch packet.format {
            case .pcm16: renderer.playAudio(packet.payload)
            case .opus: renderer.playOpus(packet.payload)
            }
            self.frameCountLock.lock()
            self.audioFramesPlayedStorage &+= 1
            let first = !self.playedAudio
            self.playedAudio = true
            self.frameCountLock.unlock()
            if first {
                Log.info("[audio] the host sends \(packet.format == .opus ? "Opus" : "PCM")"
                         + " (asked for \(self.requestedAudio.summary))")
            }
        }
        media.onStats = { [weak self] stats in
            guard let self else { return }
            self.counterLock.lock()
            self.counters.frames = stats.framesComplete
            self.counters.dropped = stats.framesDamaged
            self.counters.askedAgain = stats.framesAsked
            self.counters.repaired = stats.framesRepaired
            self.counters.keyframesAsked = stats.keyframesAsked
            self.counters.bytes = stats.bytesReceived
            self.counters.audioFrames = stats.audioPackets
            self.counters.latencyMs = stats.rttMs > 0 ? Int(stats.rttMs.rounded()) : nil
            self.counterLock.unlock()
        }
        media.onHostConditions = { [weak self] conditions in
            Log.info("[session] the PC says: "
                     + (conditions.contains(.noSoundDevice) ? "no sound output device"
                                                            : "sound output fine or not asked for")
                     + (conditions.contains(.softwareEncoder) ? ", encoding in software"
                                                              : ", encoding in hardware"))
            DispatchQueue.main.async { self?.onHostConditions?(conditions) }
        }
        media.onHostLetGo = { [weak self] in
            Log.info("[session] the PC had heard nothing for seconds and let go of every key")
            DispatchQueue.main.async { self?.onHostLetGo?() }
        }
        media.onEnded = { [weak self] reason in
            DispatchQueue.main.async {
                // Said as what happened: the PC ending the stream is not the
                // same as it going quiet, and the second is the network's.
                guard let self else { return }
                self.wentSilent = reason == .silent
                // It has said its last. Left running, the watchdog counted
                // on and asked for a restart of its own, over a channel only
                // just connecting.
                self.watchdog?.cancel()
                self.watchdog = nil
                self.onPhase?(.failed(StreamSession.endedMessage(reason,
                                                                 reopens: self.retryReopensApp,
                                                                 port: self.mediaPort)))
            }
        }
        // Holding as well as asking: until the IDR, every P-frame would only
        // fail in a decoder that has lost what it refers to.
        // Not while an IDR is already queued: see `idrOnItsWay`.
        decoder.onKeyframeNeeded = { [weak self] in
            guard let self, !self.idrOnItsWay else { return }
            self.media.holdUntilKeyframe()
        }
    }

    /// What to say when the stream could not be opened, by why.
    static func startFailureText(_ failure: MediaClient.StartFailure?, host: String) -> String {
        switch failure {
        case .unresolved:
            return "This Mac couldn't find \(host) to open the stream. Check the Mac is "
                + "online, then Try Again."
        case .noIPv4:
            return "\(host) can only be reached over IPv6 here, and the stream needs IPv4. "
                + "Connect by the PC's IPv4 address, or its Tailscale address starting "
                + "100., then Try Again."
        case .noRoute:
            return "This Mac has no route to \(host) right now. Check the Mac's Wi-Fi or "
                + "network, then Try Again."
        case .socket, nil:
            return "This Mac couldn't open the stream. Try Again; if it keeps happening, "
                + "quit and reopen SolStream."
        }
    }

    // MARK: - Decoding off the receive thread

    private let decodeQueue = DispatchQueue(label: "solstream.decode", qos: .userInteractive)
    private let pendingLock = NSLock()
    private var pending = PendingFrames()   // guarded by pendingLock
    private var draining = false            // guarded by pendingLock
    private var keyframesTaken: UInt64 = 0  // guarded by pendingLock

    /// From the receive thread: queued, and the queue woken if it is idle.
    /// Not private: the tests are the PC.
    func enqueueVideo(_ annexB: Data, isIdr: Bool) {
        pendingLock.lock()
        let verdict = pending.push(annexB, isIdr: isIdr)
        let dropped = pending.lastDropped
        let wake = !draining && pending.hasFrames
        if wake { draining = true }
        pendingLock.unlock()
        if verdict == .droppedBacklog {
            // Fallen too far behind to catch up in order: what waited is gone,
            // so nothing built on it decodes until the next IDR, asked for now.
            Log.error("[decode] fell \(dropped.frames) frames behind, the oldest by "
                      + "\(Int(dropped.waited * 1000)) ms; waiting for an IDR")
            media.holdUntilKeyframe()
        }
        guard wake else { return }
        decodeQueue.async { [weak self] in self?.drainVideo() }
    }

    private func drainVideo() {
        while true {
            pendingLock.lock()
            let frame = pending.takeNext()
            if frame == nil { draining = false }
            if frame?.isIdr == true { keyframesTaken &+= 1 }
            pendingLock.unlock()
            guard let frame else { return }
            decoder?.decode(frame.data, isIDR: frame.isIdr)
        }
    }

    /// Whether an IDR is queued for the decoder and not yet decoded. Then a
    /// keyframe the decoder asks for is already on its way: holding the
    /// stream for another would freeze the picture behind the one that
    /// repairs it -- the decoder, a few frames behind the receive thread now,
    /// finds a failure only after the IDR has passed the hold.
    private var idrOnItsWay: Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return pending.idrWaiting
    }

    /// Start the stream. Frames go to every attached window.
    func start() {
        guard !isRunning else { return }
        isRunning = true

        // Started here rather than in init: the renderer holds the output device
        // open, and a session that is built but never run should not take it.
        //
        // And only when audio was asked for. `config.audio` false means the
        // host is sending none, so the renderer that was built anyway opened the
        // default output device, kept a CoreAudio unit running and had nothing
        // whatever to play through it for the length of the session.
        //
        // And after the socket has opened, not before it. The host sends
        // nothing until this Mac's first datagram reaches it, and building the
        // renderer starts the output device on this thread -- some 90 ms for
        // the first one in a process -- so built first, it held the first
        // picture back by that long. Now the device starts while the host's
        // answer is on its way. A session that fails to start never takes it.
        onPhase?(.waitingForVideo)
        guard media.start() else {
            onPhase?(.failed(Self.startFailureText(media.startFailure, host: host)))
            isRunning = false
            return
        }
        if wantsAudio {
            // Configured before the receive thread can see it -- sound that
            // arrives sooner is dropped there, as it is for a renderer that
            // has not started -- so the first sound played already has the
            // chosen level and the chosen cushion.
            let renderer = AudioRenderer()
            loggedAudio = nil   // every session says what it starts with
            applyAudioSettings(to: renderer)
            renderer.mayRest = soundMayRest
            audioLock.lock()
            audioRenderer = renderer
            audioLock.unlock()
            observeAudioSettings()
        }
        startWatchdog()
        Log.info("[session] started for \(host), canvas \(Int(canvasSize.width))x\(Int(canvasSize.height))")
    }

    /// Notice when the picture stops, and try the cheap fix before saying so.
    ///
    /// A stalled stream used to look exactly like a still one: the last frame
    /// stayed on screen indefinitely, with no spinner, no error and no way to
    /// tell a frozen stream from an application that simply was not redrawing.
    /// The overwhelmingly common cause is a single frame that could not be
    /// decoded — a dropped packet in a reference frame — after which every
    /// later frame refers to something the decoder does not have. Asking for a
    /// keyframe fixes that outright, so ask before reporting anything.
    private func startWatchdog() {
        // Before the timer exists, so its first event sees this session's start.
        liveness = LivenessWatch(startedAt: Self.awakeNow())
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 1, repeating: .milliseconds(500), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.checkLiveness() }
        watchdog = timer
        timer.resume()
    }

    private func checkLiveness() {
        frameCountLock.lock()
        let delivered = framesDelivered
        frameCountLock.unlock()

        let what = delivered == 0 ? "no picture yet" : "no frames"
        let silentFor = media.silentFor
        switch liveness.check(delivered: delivered, silent: silentFor >= LivenessWatch.silence,
                              now: Self.awakeNow()) {
        case .quiet:
            break
        case .resumed:
            Log.info("[watchdog] frames resumed")
            report(.live)
        case .stalled(let stalled, let request):
            Log.info("[watchdog] \(what) for \(String(format: "%.1f", stalled))s; "
                     + "asking for a keyframe (\(request)/\(LivenessWatch.maxKeyframeRequests))")
            media.requestKeyframe()
            report(.stalled(seconds: Int(stalled)))
        case .unheard(let stalled, let first):
            if first {
                Log.info("[watchdog] nothing at all from the PC for "
                         + "\(String(format: "%.1f", silentFor))s; waiting for it")
            }
            // For when it is back: goes out with every report until answered.
            media.requestKeyframe()
            report(.stalled(seconds: Int(stalled)))
        case .lost(let stalled):
            Log.error("[watchdog] \(what) for \(String(format: "%.1f", stalled))s "
                      + "after \(LivenessWatch.maxKeyframeRequests) keyframe requests; "
                      + "giving up on recovery")
            report(.lost)
        }
    }

    private func report(_ liveness: Liveness) {
        DispatchQueue.main.async { [weak self] in
            self?.onLiveness?(liveness)
        }
    }

    /// Tear the session down. Synchronous, always: `media.stop()` sends the BYE,
    /// shuts the socket down and waits up to a second for the receive thread to
    /// leave, which is what `applicationWillTerminate` relies on -- the host has
    /// to see the BYE or it stays busy for the next client.
    /// Stop following the sound settings and hand the output device back.
    private func releaseAudioRenderer() {
        stopObservingAudioSettings()
        audioLock.lock()
        let renderer = audioRenderer
        audioRenderer = nil
        audioLock.unlock()
        renderer?.stop()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        // Nothing more for the decoder: what waits is dropped, and the one it
        // is decoding finishes before the decoder is shut down below.
        pendingLock.lock()
        pending.stop()
        let (caughtUp, longestWait) = (pending.timesCaughtUp, pending.longestWait)
        pendingLock.unlock()
        watchdog?.cancel()
        watchdog = nil
        // The windows go first of all. Whatever this session decodes from here
        // on -- the frames still inside the decoder, which keeps producing
        // them through the second `media.stop()` may wait, and its drain below
        // -- came after the windows put up "Applying settings…" or "Lost the
        // connection", and drawn, took the card down, Try Again with it, over
        // a frozen picture. The callback reads the list under the lock, so an
        // empty list is simply nobody to draw for.
        sinkLock.lock()
        let leaving = sinks
        sinks.removeAll()
        sinkLock.unlock()
        // And they let go of this session's pictures, which their texture
        // caches would otherwise hold for as long as they stay open.
        leaving.forEach { $0.releasePictures() }
        // Silence the socket before releasing anything its callbacks touch. The
        // audio callback runs on the receive thread roughly 200 times a second
        // and dereferences `audioRenderer`; stopping the client first is what
        // makes releasing it afterwards safe rather than probably safe.
        media.stop()
        decodeQueue.sync {}
        decoder?.shutdown()
        decoder = nil
        releaseAudioRenderer()
        // The pointer numbers were collected all along and never once read, so
        // "my clicks stopped working" left no trace on this side at all — the
        // whole diagnosis had to come from the host. `dropped` being large is
        // the specific signature of a resize pause that never ended.
        sinkLock.lock()
        let pointer = pointerStats?()
        sinkLock.unlock()
        let pointerNote = pointer.map { moved, sent, dropped in
            ", pointer \(sent) sent of \(moved) moves"
                + (dropped > 0 ? ", \(dropped) dropped mid-resize" : "")
        } ?? ""
        // Damaged is lost for good; repaired is what would have been, before
        // the host sent lost parts again.
        let counters = mediaCounters
        // The decoder, when it held pictures up and got through them again.
        let decoderNote = caughtUp == 0 ? ""
            : ", decoder behind and caught up \(caughtUp) times, at most by "
                + "\(Int(longestWait * 1000)) ms"
        Log.info("[session] stopped — \(counters.frames) frames, "
                 + "\(counters.dropped) damaged, \(counters.repaired) repaired of "
                 + "\(counters.askedAgain) asked for again, "
                 + "\(counters.keyframesAsked) keyframe requests, "
                 + "round trip \(counters.latencyMs.map { "\($0) ms" } ?? "unknown"), "
                 + "\(audioFramesPlayed) audio packets" + decoderNote + pointerNote)
    }

    deinit {
        stopObservingAudioSettings()
    }

    // MARK: - Sound settings

    /// Volume, mute and buffering apply to a playing stream as they are. Sound
    /// on or off does not -- the host's audio capture is fixed when the media
    /// session opens -- and is whoever restarts the session's business.
    ///
    /// `StreamSettings.volume` is where the slider sits, and this is the one
    /// place it becomes a gain, so the popover and the Settings window share
    /// one loudness curve.
    private func applyAudioSettings(to renderer: AudioRenderer) {
        let settings = StreamSettings.shared
        let remote = StreamSettings.isRemote(host: StreamSettings.route(host: host,
                                                                        reached: reachedAddress))
        let buffering = settings.audioBuffering.resolved(remote: remote)
        renderer.volume = AudioRenderer.amplitude(forPosition: settings.volume)
        renderer.isMuted = settings.isMuted
        renderer.buffering = buffering

        // A stream that is silent because mute was remembered from yesterday,
        // or the volume left at nothing, otherwise logs exactly like one that
        // plays. Said when the session starts and again whenever mute or the
        // buffering changes, but not for the volume alone: a slider drag
        // changes it on every mouse move.
        let state = LoggedAudio(muted: settings.isMuted, buffering: buffering)
        guard state != loggedAudio else { return }
        loggedAudio = state
        let percent = Int((settings.volume * 100).rounded())
        Log.info("[audio] volume \(percent)%\(state.muted ? ", muted" : ""), "
                 + "buffering \(buffering.rawValue) "
                 + "(\(settings.audioBuffering.rawValue)\(remote ? ", remote" : ""))")
    }

    private struct LoggedAudio: Equatable {
        var muted: Bool
        var buffering: AudioRenderer.Buffering
    }

    /// What `applyAudioSettings` last logged. Main thread only.
    private var loggedAudio: LoggedAudio?

    private func observeAudioSettings() {
        guard settingsObserver == nil else { return }
        // Every change is applied, whatever it was: all three setters are
        // cheap and idempotent, and sorting out which setting moved would only
        // be a second copy of StreamSettings' keys to keep in step.
        settingsObserver = NotificationCenter.default.addObserver(
            forName: StreamSettings.didChange, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.audioLock.lock()
            let renderer = self.audioRenderer
            self.audioLock.unlock()
            if let renderer { self.applyAudioSettings(to: renderer) }
        }
    }

    private func stopObservingAudioSettings() {
        guard let settingsObserver else { return }
        NotificationCenter.default.removeObserver(settingsObserver)
        self.settingsObserver = nil
    }

    // MARK: - Input

    /// One input event, as SMTInput built it. The sequence number, the
    /// redundancy and the repeat timer are MediaClient's.
    func sendInput(_ event: Data) {
        media.sendInput(event)
    }

    /// Whether `sendInput` reaches the host now. False before `start()` and
    /// after `stop()`, when MediaClient drops what it is given.
    var acceptsInput: Bool { media.isRunning }


    // MARK: - Sinks

    func attach(_ view: MetalView) {
        sinkLock.lock()
        if !sinks.contains(where: { $0 === view }) {
            sinks.append(view)
        }
        let count = sinks.count
        sinkLock.unlock()
        Log.info("[session] \(count) window(s) attached")
    }

    /// How many windows the pictures go to, for the tests.
    var viewCount: Int {
        sinkLock.lock()
        defer { sinkLock.unlock() }
        return sinks.count
    }

    func detach(_ view: MetalView) {
        sinkLock.lock()
        sinks.removeAll { $0 === view }
        let remaining = sinks.count
        sinkLock.unlock()
        Log.info("[session] \(remaining) window(s) attached")
    }

}

/// The watchdog's arithmetic, apart from its timer and the decoder so it can be
/// tested with frame counts and clock readings.
struct LivenessWatch {
    /// At 60fps a frame is due every 16ms, so a second of silence is not a
    /// hiccup. Long enough not to fire on a garbage-collection pause, short
    /// enough that the user has not yet started clicking things twice.
    static let stallThreshold: TimeInterval = 1.0
    /// Most stalls are one undecodable frame, and a keyframe fixes them without
    /// anybody noticing. Past five seconds of asking, the problem is the
    /// connection and no amount of further asking will produce a picture.
    static let maxKeyframeRequests = 5
    /// How long a session may go without decoding its first picture before
    /// that is treated as a stall that began when it started.
    ///
    /// It used to be exempt for as long as it lasted, on the grounds that
    /// "Waiting for video" was already saying so. But a session whose keyframe
    /// never decodes -- one that arrives damaged every time on a lossy relay,
    /// or a decoder that cannot be built -- then waited for ever: a black
    /// window on a first connection, and a frozen one after a restart, with no
    /// request from here, no "Lost the stream" and no Try Again. A first
    /// picture normally takes a round trip and a keyframe, well inside this.
    static let firstPictureGrace: TimeInterval = 3.0
    /// The host says something ten times a second, pictures or not. This long
    /// without any of it, and it is not a picture that is missing but the
    /// network, or the PC.
    static let silence: TimeInterval = 1.0
    /// However often the host has gone quiet in between, this long with no
    /// picture is a stream that is lost.
    static let longestStall: TimeInterval = 15

    enum Action: Equatable {
        /// Nothing to say.
        case quiet
        /// Pictures again after a stall was reported.
        case resumed
        /// No pictures for `seconds`; ask for keyframe number `request`.
        case stalled(seconds: TimeInterval, request: Int)
        /// No pictures, and nothing else from the host either. Nothing asked
        /// of it arrives, and a new session would be asked for in vain: the
        /// one there is goes on by itself if the network is back within the
        /// five seconds MediaClient gives it. `first` of them in a row.
        case unheard(seconds: TimeInterval, first: Bool)
        /// Still nothing after every request. Only a new session will help.
        case lost(seconds: TimeInterval)
    }

    private let startedAt: Date
    private var lastSeenFrameCount: UInt64 = 0
    private var stalledSince: Date?
    private var keyframeRequests = 0
    private var reportedLost = false
    private var wasUnheard = false

    init(startedAt: Date) {
        self.startedAt = startedAt
    }

    mutating func check(delivered: UInt64, silent: Bool = false, now: Date) -> Action {
        if delivered != lastSeenFrameCount {
            lastSeenFrameCount = delivered
            wasUnheard = false
            guard stalledSince != nil else { return .quiet }
            stalledSince = nil
            keyframeRequests = 0
            reportedLost = false
            return .resumed
        }

        if stalledSince == nil {
            if delivered > 0 {
                stalledSince = now
                return .quiet
            }
            // Nothing decoded yet. "Waiting for video" says so for the grace
            // period; past it, the stall is counted from the start.
            guard now.timeIntervalSince(startedAt) >= Self.firstPictureGrace else {
                return .quiet
            }
            stalledSince = startedAt
        }
        let stalled = now.timeIntervalSince(stalledSince ?? now)
        guard stalled >= Self.stallThreshold else { return .quiet }

        if silent {
            // The requests start again once it is heard, so that it has time
            // to answer them.
            keyframeRequests = 0
            defer { wasUnheard = true }
            return reportedLost ? .quiet : .unheard(seconds: stalled, first: !wasUnheard)
        }
        wasUnheard = false

        if keyframeRequests < Self.maxKeyframeRequests, stalled < Self.longestStall {
            keyframeRequests += 1
            return .stalled(seconds: stalled, request: keyframeRequests)
        }
        guard !reportedLost else { return .quiet }
        reportedLost = true
        return .lost(seconds: stalled)
    }
}

extension StreamSession {
    /// A sentence for a PC whose SolStream is older than this Mac's.
    ///
    /// Features that need both ends -- keys typed with this Mac's layout was
    /// the first -- do nothing while the PC is behind, and nothing says why:
    /// the PC updates only when somebody clicks its notification, and it had
    /// sat at 1.0.5 for three releases. A host that says no version predates
    /// saying one, so it is older than any Mac that reads it. Nil for a Mac
    /// with no version of its own -- a development build -- which cannot say.
    static func outdatedHostNote(hostVersion: String?, macVersion: String) -> String? {
        guard let mac = ReleaseVersion(macVersion), mac.parts != [0, 0, 0] else { return nil }
        if let said = hostVersion {
            guard let host = ReleaseVersion(said), host < mac else { return nil }
            return "SolStream on the PC is \(host.text), older than this Mac's \(mac.text). "
                + "Update it on the PC so everything works."
        }
        return "SolStream on the PC is older than this Mac's \(mac.text). "
            + "Update it on the PC so everything works."
    }
}

extension StreamSession {
    /// Why the stream ended, and what Try Again does about it: it opens the
    /// app again, through the app list, which says why when it can't; a whole
    /// display, with no app to open, goes back to the list.
    static func endedMessage(_ reason: MediaClient.EndReason, reopens: Bool,
                             port: UInt16? = nil) -> String {
        let ended: String
        switch reason {
        case .hostEnded: ended = "The PC ended the stream."
        case .silent: ended = "The PC stopped sending the picture."
        case .neverHeard: ended = nothingArrived(from: "the PC", port: port)
        }
        return ended + (reopens ? " Try Again opens the app again."
                                : " Try Again goes back to the app list.")
    }

    /// What to say of a stream that opened and then heard nothing at all: not
    /// that the PC stopped, which it may not have, but that nothing arrived,
    /// and the port to look at. A firewall is the likely cause and not the
    /// only one -- a PC that went to sleep just then hears nothing either --
    /// so it is offered, not asserted.
    static func nothingArrived(from pc: String, port: UInt16?) -> String {
        let named = port.map { "UDP port \($0)" } ?? "the stream's UDP port"
        return "Nothing from \(pc) reached this Mac. A firewall, a VPN or the network "
            + "between them may be blocking \(named)."
    }

    /// The card for a stream that restarting has not brought back: see
    /// `AppDelegate.wire`. One that never heard the PC names the port; one
    /// that did hear it has a PC that is answering and showing nothing.
    static func lostDetail(pc: String, heardHost: Bool, port: UInt16) -> String {
        guard heardHost else {
            return nothingArrived(from: pc, port: port)
                + " Check the PC is awake too, then choose Try Again."
        }
        return "\(pc) answers but sends no picture. Check it isn't locked "
            + "or showing a Windows prompt, and that nothing on the "
            + "network blocks SolStream, then choose Try Again."
    }
}
