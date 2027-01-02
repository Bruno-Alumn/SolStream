import Foundation
import AudioUnit
import CoreAudio
import AVFoundation
import os
import SolStreamLogging

/// Plays the host's sound -- 16-bit PCM, or Opus decoded on the way in --
/// through the default output AudioUnit.
///
/// Packets arrive from the stream connection, are decoded if they need to be,
/// and are queued in a ring buffer for the AudioUnit's render callback.
public final class AudioRenderer {
    private(set) var audioUnit: AudioUnit?
    /// Whether the unit is playing, and whether `stop()` has been called;
    /// written by the main thread's stop() and the receive thread's retry,
    /// read by both.
    let state = OSAllocatedUnfairLock(initialState: (running: false, stopped: false))
    private var isRunning: Bool { state.withLock { $0.running } }

    /// Whether the output is resting, there being nothing to play; see
    /// `OutputRest`. Set on `retryQueue`, ended on the receive thread.
    let rest = OSAllocatedUnfairLock(initialState: OutputRest())
    private var restTimer: DispatchSourceTimer?
    /// Each is said in the log once: a quiet PC does this all day.
    private var saidResting = false

    /// Why the sound could not be started, while it cannot: the step that
    /// failed and its status. Nil while playing, and before the first try.
    public var failure: String? { failureLock.withLock { $0 } }
    private let failureLock = OSAllocatedUnfairLock<String?>(initialState: nil)
    /// When a failed start was last retried, in uptime nanoseconds; receive
    /// thread only.
    private var lastAttempt: UInt64 = 0
    /// Where a retry builds the unit, and where `stop()` waits for one: off
    /// the receive thread, which carries the picture too, and a start can take
    /// a long while when the sound server is unwell. Every change to
    /// `audioUnit` after `init` happens on this queue.
    let retryQueue = DispatchQueue(label: "com.solstream.audio.retry")

    // Audio format: 16-bit signed PCM, 48kHz, stereo
    private let sampleRate: Double = 48000
    private let channelCount: UInt32 = 2

    /// Interleaved stereo samples waiting to be played (internal for the callback).
    let ringBuffer = AudioRingBuffer(latency: Buffering.lowLatency.latency)
    /// Volume and mute, read by the render callback (internal for the callback).
    let gain = AudioGain()

    /// How much audio is held before playing, traded against latency.
    public enum Buffering: String, CaseIterable, Sendable {
        /// The least delay; right on a wired or good home network.
        case lowLatency
        /// More cushion, for Wi-Fi and the internet, where packets arrive in
        /// clumps and a thin buffer runs dry between them.
        case steady

        /// Steady roughly doubles each figure: a Wi-Fi or internet path
        /// delivers in clumps tens of milliseconds apart, and a 50 ms target
        /// with a 120 ms ceiling both runs dry between clumps and trims away
        /// the backlog a clump leaves, which is the cushion for the next gap.
        /// Low latency gives that backlog back once it has gone unused; see
        /// `AudioRingBuffer.settleMilliseconds`.
        var latency: AudioRingBuffer.Latency {
            switch self {
            case .lowLatency:
                return .init(prefillMilliseconds: 25, targetMilliseconds: 50, ceilingMilliseconds: 120,
                             settles: true)
            case .steady:
                return .init(prefillMilliseconds: 60, targetMilliseconds: 100, ceilingMilliseconds: 220)
            }
        }
    }

    /// 0...1, applied to every sample played, as amplitude. A change is ramped
    /// over 10 ms, so a slider drag never clicks. Safe to set from any thread
    /// while the stream plays. A slider's position goes through
    /// `amplitude(forPosition:)` first.
    public var volume: Float {
        get { gain.volume }
        set { gain.volume = newValue }
    }

    /// The amplitude for a volume slider at `position` (0...1).
    ///
    /// Heard loudness goes roughly as amplitude to the power 0.6, so a slider
    /// that maps straight to amplitude is -6 dB at its middle -- still most of
    /// the way to full -- and squeezes everything from quiet to silent into its
    /// bottom tenth. Squared, the middle is -12 dB, which sounds about half as
    /// loud, and a tenth of the way along is -40 dB rather than -20.
    public static func amplitude(forPosition position: Float) -> Float {
        let clamped = position.isNaN ? 1 : min(max(position, 0), 1)
        return clamped * clamped
    }

    /// Silence without stopping the stream or forgetting the volume. The unit
    /// keeps running and keeps draining the buffer, so unmuting resumes in
    /// step with the picture rather than from a backlog built up while muted.
    public var isMuted: Bool {
        get { gain.isMuted }
        set { gain.isMuted = newValue }
    }

    /// See `Buffering`. Safe to change while the stream plays, and nothing is
    /// interrupted to apply it: a lower ceiling trims the backlog down a few
    /// milliseconds per packet, and a larger cushion is built the next time
    /// playback primes -- which on the paths that need it is the next underrun.
    /// Set it from one thread at a time; StreamSession uses the main thread.
    public var buffering: Buffering = .lowLatency {
        didSet {
            guard buffering != oldValue else { return }
            ringBuffer.setLatency(buffering.latency)
        }
    }

    public init() {
        retryQueue.setSpecific(key: Self.onRetryQueue, value: true)
        setupAudio()
        let timer = DispatchSource.makeTimerSource(queue: retryQueue)
        timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.restIfQuiet() }
        timer.resume()
        restTimer = timer
    }

    private static let onRetryQueue = DispatchSpecificKey<Bool>()

    /// Stop the output once it has had nothing but silence for a while. On
    /// `retryQueue`, as the start that ends the rest is, so they never cross.
    private func restIfQuiet() {
        guard isRunning, let audioUnit,
              rest.withLock({ $0.rests(at: DispatchTime.now().uptimeNanoseconds) }) else { return }
        AudioOutputUnitStop(audioUnit)
        if !saidResting {
            saidResting = true
            Log.info("[audio] nothing to play; the output rests until there is")
        }
    }

    /// Whether these samples are to be played: not silence arriving while the
    /// output rests, which would only fill the buffer. The first sound after
    /// a rest starts the output again, and waits for it in the buffer.
    /// Receive thread.
    private func wakesOrPlays(_ samples: UnsafeBufferPointer<Int16>) -> Bool {
        let sound = samples.contains { $0 > Self.silence || $0 < -Self.silence }
        let now = DispatchTime.now().uptimeNanoseconds
        let decision = rest.withLock { state -> OutputRest.Packet in
            let packet = state.packet(isSound: sound, at: now)
            if packet == .wake { prepareWake(at: now) }
            return packet
        }
        switch decision {
        // Nor silence ahead of the first sound for an output just started: it
        // would only make that sound late.
        case .play: return sound || !ringBuffer.awaitsSound
        case .drop: return false
        case .wake:
            startAgain()
            return true
        }
    }

    /// Whether the output may rest: not while the Mac is kept awake anyway.
    /// See `OutputRest`.
    public var mayRest: Bool {
        get { rest.withLock { $0.isAllowed } }
        set {
            let now = DispatchTime.now().uptimeNanoseconds
            let woke = rest.withLock { state -> Bool in
                guard state.allow(newValue, at: now) else { return false }
                prepareWake(at: now)
                return true
            }
            if woke { startAgain() }
        }
    }

    private let wake = OSAllocatedUnfairLock(initialState: OutputWake())

    /// Whether the output was started and never came to ask for anything:
    /// CoreAudio's server or the device went as it was. `stalled`
    /// waits for a first read, which would be for ever.
    private func neverWoke() -> Bool {
        let asked = ringBuffer.wasAsked
        return wake.withLock { $0.failed(asked: asked, at: DispatchTime.now().uptimeNanoseconds) }
    }

    /// Reset the ring buffer, gain ramp, and wake watchdog while `rest` is
    /// still locked so no concurrent receive-thread packet sees
    /// `isResting == false` against stale pre-rest state or has its samples
    /// cleared by `startOver()`.
    private func prepareWake(at now: UInt64) {
        let asked = ringBuffer.wasAsked
        // First, so that a packet in between does not see what the output
        // asked for before the rest and take it for awake.
        ringBuffer.startOver()
        gain.startOver()
        wake.withLock { $0.started(asked: asked, at: now) }
    }

    /// Start the output after a rest, for a sound that has come or a stream
    /// that is watched again.
    private func startAgain() {
        retryQueue.async { [weak self] in
            guard let self, self.isRunning, let audioUnit = self.audioUnit,
                  !self.rest.withLock({ $0.isResting }) else { return }
            let status = AudioOutputUnitStart(audioUnit)
            guard status != noErr else { return }
            // Built again by the next packet, as after any failed start.
            self.fail("starting the output again", status)
            self.state.withLock { $0.running = false }
        }
    }

    /// At or below this a sample is digital silence, give or take the last
    /// bits a dither or a codec leaves in it: -72 dBFS. Well under
    /// `audibleThreshold`, so no quiet passage is ever cut.
    static let silence: Int16 = 8

    deinit {
        // `stop` holds on to this until the unit has stopped, so only one
        // never stopped has anything left to wait for here.
        restTimer?.cancel()
        if !state.withLock({ $0.stopped }) {
            if DispatchQueue.getSpecific(key: Self.onRetryQueue) != true { retryQueue.sync {} }
            if let audioUnit { AudioOutputUnitStop(audioUnit) }
        }
        if let audioUnit {
            AudioUnitUninitialize(audioUnit)
            // Uninitialize releases the unit's resources but not the instance
            // itself. Without this each session left a live HAL output unit
            // behind — and every one of them holds a render callback whose
            // refcon is this object.
            AudioComponentInstanceDispose(audioUnit)
        }
        audioUnit = nil
    }

    /// Play one packet of 16-bit PCM, 48 kHz stereo, interleaved. Called from
    /// the stream connection's receive thread.
    public func playAudio(_ data: Data) {
        guard !data.isEmpty, isRunningOrRetried() else { return }

        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let count = raw.count / MemoryLayout<Int16>.stride
            // Whole stereo frames only — see AudioRingBuffer on why a stray odd
            // sample is not a rounding error but a permanent channel swap.
            let usable = count - (count % 2)
            guard usable > 0 else { return }
            let samples = UnsafeBufferPointer(start: base.assumingMemoryBound(to: Int16.self),
                                              count: usable)
            guard wakesOrPlays(samples) else { return }
            noteLevel(samples)
            lastPacketSamples = usable
            lastPacketWasOpus = false
            ringBuffer.write(samples)
        }
    }

    /// Play one Opus packet. Called from the stream connection's receive
    /// thread, and only ever from that one thread: the decoder keeps state
    /// from one packet to the next.
    ///
    /// - Returns: false when the packet could not be decoded.
    @discardableResult
    public func playOpus(_ packet: Data) -> Bool {
        guard !packet.isEmpty, isRunningOrRetried() else { return false }
        let decoder = opusDecoder ?? {
            let made = OpusDecoder(sampleRate: sampleRate, channels: Int(channelCount))
            opusDecoder = made
            return made
        }()
        return decoder.decode(packet) { samples in
            let usable = samples.count - (samples.count % 2)
            guard usable > 0 else { return }
            let whole = UnsafeBufferPointer(rebasing: samples[0..<usable])
            guard wakesOrPlays(whole) else { return }
            noteLevel(whole)
            lastPacketSamples = usable
            lastPacketWasOpus = true
            ringBuffer.write(whole)
        }
    }

    /// Something in place of `packets` that never came, each as long as the
    /// last one that did, up to 60 ms in all. Without it the timeline closed
    /// up over the hole: the sound jumped, and the next underrun came sooner.
    /// Opus carries its sound on across the hole; PCM, of which the decoder
    /// has had nothing to carry on from, fades out and in again.
    /// Receive thread only, as playAudio is.
    public func fillGap(packets: Int) {
        guard packets > 0, lastPacketSamples > 0, isRunning,
              !rest.withLock({ $0.isResting }) else { return }
        let cap = Int(sampleRate) * Int(channelCount) * 60 / 1000
        let count = min(packets * lastPacketSamples, cap)
        Self.fill(count, of: ringBuffer, with: lastPacketWasOpus ? opusDecoder : nil)
    }

    /// `fillGap`, apart from the output so that it can be tested.
    static func fill(_ count: Int, of ring: AudioRingBuffer, with opus: OpusDecoder?) {
        var left = count - count % 2
        while left > 0, let opus {
            var got = 0
            var isLate = false
            guard opus.conceal({ samples in
                got = min(samples.count, left)
                isLate = !ring.writeForLost(UnsafeBufferPointer(rebasing: samples[..<got]))
            }), got > 0 else { break }
            guard !isLate else { return }
            left -= got
        }
        ring.writeSilence(left)
    }

    /// When packets started arriving with nothing asked for, in uptime
    /// nanoseconds; zero while the device asks. And when the last packet
    /// came. Receive thread only.
    private var stallSince: UInt64 = 0
    private var lastPacketAt: UInt64 = 0

    /// Whether output has stalled: the device has asked for nothing for two
    /// seconds of packets arriving -- arriving all along, not two sounds with
    /// a silence between: the host sends nothing while the PC is quiet, and a
    /// short sound ended before the device read it was measured across the
    /// silence to the next one. Nor before the device has asked for anything
    /// at all since the unit started: a slow one is starting, not stalled.
    ///
    /// Asked, whether or not it was given anything: an output started for a
    /// stream watched again may have nothing to play for an hour, and when
    /// CoreAudio stopped calling in that hour, going by what had been played
    /// took it for one still starting, and the sound stayed off. `since` and
    /// `lastPacket` are the caller's to keep between calls.
    static func stalled(askedLately: Bool, wasAsked: Bool, since: inout UInt64,
                        lastPacket: inout UInt64, now: UInt64) -> Bool {
        let paused = lastPacket != 0 && now &- lastPacket > 250_000_000
        lastPacket = now
        if askedLately || !wasAsked {
            since = 0
            return false
        }
        if since == 0 || paused {
            since = now
            return false
        }
        guard now &- since > 2_000_000_000 else { return false }
        since = 0
        return true
    }

    /// Samples in the last packet played, for `fillGap`. Receive thread only.
    private var lastPacketSamples = 0

    /// Running, or -- after a start that failed -- started now, at most every
    /// two seconds. A failure was final for the session: every packet was
    /// dropped while the pill said the PC was quiet. What stopped it (no output
    /// device yet, another app holding one) usually passes. Receive thread.
    private func isRunningOrRetried() -> Bool {
        let now = state.withLock { $0 }
        if now.running {
            // Nothing is read out while it rests, and nothing is wrong.
            guard !rest.withLock({ $0.isResting }) else { return true }
            let stalled = Self.stalled(askedLately: ringBuffer.wasAsked(within: 1.5),
                                       wasAsked: ringBuffer.wasAsked,
                                       since: &stallSince, lastPacket: &lastPacketAt,
                                       now: DispatchTime.now().uptimeNanoseconds)
            guard neverWoke() || stalled else { return true }
            // Running by its own account, and nothing read out for seconds
            // while packets arrive: CoreAudio stopped calling -- its server
            // restarted, or the device went with nothing to fall back on. A
            // retry only ever ran for a unit that had not started, so the
            // sound stayed off for the session and the pill blamed the PC.
            Log.error("[audio] the Mac's sound output stopped taking sound; starting it again")
            failureLock.withLock { $0 = "the Mac's sound output stopped" }
            state.withLock { $0.running = false }
            lastAttempt = 0
            return isRunningOrRetried()
        }
        if now.stopped { return false }
        let tick = DispatchTime.now().uptimeNanoseconds
        guard tick - lastAttempt >= 2_000_000_000 else { return false }
        lastAttempt = tick
        // Packets meanwhile are dropped, as they were while it was not running.
        retryQueue.async { [self] in rebuild() }
        return false
    }

    /// One try at starting a failed output again. On `retryQueue`.
    ///
    /// Not once it runs: a device slow to start -- a headset, an AirPlay
    /// speaker -- holds the first try up while packets ask for more of them,
    /// and each of those then took down the output that had just started.
    func rebuild() {
        guard !state.withLock({ $0.stopped || $0.running }) else { return }
        tearDownUnit()
        // What waited as the old output died, however long ago that was.
        ringBuffer.startOver(afterRest: false)
        setupAudio()
        if isRunning { Log.info("[audio] sound started on a later try") }
    }

    // MARK: - Whether anything can be heard

    /// When a sample last rose above silence, in uptime nanoseconds; zero
    /// before one has. Written on the receive thread, read on the main one.
    private let audibleLock = OSAllocatedUnfairLock(initialState: UInt64(0))

    /// Below this a sample is silence -- a PC's dither, a codec's floor --
    /// not sound: about -54 dBFS.
    static let audibleThreshold: Int16 = 64

    private func noteLevel(_ samples: UnsafeBufferPointer<Int16>) {
        guard samples.contains(where: { $0 > Self.audibleThreshold || $0 < -Self.audibleThreshold })
        else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        audibleLock.withLock { $0 = now }
    }

    /// Whether anything above silence has played in the last `seconds`. The
    /// count of packets says nothing about that: per-app sound sends
    /// silence, continuously, whenever the streamed app makes none.
    public func wasAudible(within seconds: Double) -> Bool {
        let last = audibleLock.withLock { $0 }
        guard last > 0 else { return false }
        // And played: sound that arrived but that the device never took --
        // its callback stopped -- is not heard, however loud it was.
        return Double(DispatchTime.now().uptimeNanoseconds - last) / 1e9 < seconds
            && ringBuffer.wasPlayed(within: seconds)
    }

    /// Built on the first Opus packet, so a stream of PCM -- from a host that
    /// predates Opus, or chosen as Lossless -- never builds a decoder.
    var opusDecoder: OpusDecoder?
    /// Whether the most recent played packet was Opus, so `fillGap` conceals
    /// with Opus only for Opus streams. Receive thread only.
    private var lastPacketWasOpus = false

    /// Stop audio playback. Not waited for: a headset or an AirPlay speaker
    /// can take its time to start, the stop comes after that, and this is
    /// called on the main thread as a stream closes.
    public func stop() {
        state.withLock { $0 = (running: false, stopped: true) }
        restTimer?.cancel()
        // After any retry under way, which is what may be changing the unit.
        retryQueue.async { [self] in
            if let audioUnit { AudioOutputUnitStop(audioUnit) }
        }
    }

    /// Let go of a unit built by a start that failed part way, before trying
    /// again.
    private func tearDownUnit() {
        guard let audioUnit else { return }
        AudioOutputUnitStop(audioUnit)
        AudioUnitUninitialize(audioUnit)
        AudioComponentInstanceDispose(audioUnit)
        self.audioUnit = nil
    }

    private func fail(_ step: String, _ status: OSStatus) {
        Log.error("[audio] \(step) failed: \(status)")
        failureLock.withLock { $0 = "\(step) (code \(status))" }
    }

    // MARK: - Private

    /// Build the output unit, and only claim to be running once it really is.
    ///
    /// Every call in here returns an OSStatus and every one of them used to be
    /// thrown away, with `isRunning` set at the end no matter what happened. A
    /// unit that never initialised or never started then went on accepting
    /// packets into the ring buffer, and the ring buffer's only reader is a
    /// render callback CoreAudio was never going to call — so the failure
    /// presented as audio that is simply silent, with a buffer that fills and
    /// trims itself forever and not one line anywhere saying why. Each step now
    /// stops at the first failure and names it with its status code, because
    /// that number is the only thing that distinguishes "no output device" from
    /// "format refused" after the fact.
    private func setupAudio() {
        // A new unit: what the last one read says nothing about this one, and
        // a device slow to start -- a headset changing profile, an AirPlay
        // speaker connecting -- is not stalled before it has read once.
        ringBuffer.forgetPlayed()
        gain.startOver()
        // Describe the audio unit.
        var componentDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            // The other one is the same without a device. Even silence takes a
            // headset away from the phone it plays for.
            componentSubType: TestRun.mayUseTheMac ? kAudioUnitSubType_DefaultOutput
                                                   : kAudioUnitSubType_GenericOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )

        guard let component = AudioComponentFindNext(nil, &componentDesc) else {
            fail("finding the output unit", -1)
            return
        }

        var unit: AudioUnit?
        let instanceStatus = AudioComponentInstanceNew(component, &unit)
        guard instanceStatus == noErr, let audioUnit = unit else {
            fail("AudioComponentInstanceNew", instanceStatus)
            return
        }
        self.audioUnit = audioUnit

        // Set the stream format: 48kHz, 16-bit signed, stereo.
        var streamFormat = AudioStreamBasicDescription.pcm16(sampleRate: sampleRate,
                                                             channels: Int(channelCount))

        let formatStatus = AudioUnitSetProperty(
            audioUnit,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            0,
            &streamFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard formatStatus == noErr else {
            fail("setting 48 kHz 16-bit stereo", formatStatus)
            return
        }

        // Set the render callback.
        var callbackStruct = AURenderCallbackStruct(
            inputProc: renderCallback,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )

        let callbackStatus = AudioUnitSetProperty(
            audioUnit,
            kAudioUnitProperty_SetRenderCallback,
            kAudioUnitScope_Global,
            0,
            &callbackStruct,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard callbackStatus == noErr else {
            fail("installing the render callback", callbackStatus)
            return
        }

        // Initialize and start.
        let initStatus = AudioUnitInitialize(audioUnit)
        guard initStatus == noErr else {
            fail("AudioUnitInitialize", initStatus)
            return
        }

        let startStatus = AudioOutputUnitStart(audioUnit)
        guard startStatus == noErr else {
            fail("AudioOutputUnitStart", startStatus)
            return
        }

        // Only now: `playAudio` gates on this, and everything it lets through
        // goes to a buffer the render callback is the sole reader of.
        rest.withLock { $0.restarted(at: DispatchTime.now().uptimeNanoseconds) }
        // Told it started is not yet started: with the device or CoreAudio's
        // server going at that moment nothing was ever asked for, and the
        // sound stayed off for the session. See `neverWoke`.
        wake.withLock { $0.built(at: DispatchTime.now().uptimeNanoseconds) }
        state.withLock { if !$0.stopped { $0.running = true } }
        failureLock.withLock { $0 = nil }
        Log.info("[audio] output unit running at 48 kHz, 16-bit stereo")
    }
}

// MARK: - AudioUnit Callback

private let renderCallback: AURenderCallback = {(
    inRefCon: UnsafeMutableRawPointer,
    ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    inTimeStamp: UnsafePointer<AudioTimeStamp>,
    inBusNumber: UInt32,
    inNumberFrames: UInt32,
    ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus in
    guard let ioData else { return noErr }

    let renderer = Unmanaged<AudioRenderer>.fromOpaque(inRefCon).takeUnretainedValue()
    let bufferList = UnsafeMutableAudioBufferListPointer(ioData)

    for buffer in bufferList {
        guard let data = buffer.mData else { continue }
        let samples = data.assumingMemoryBound(to: Int16.self)
        let sampleCount = Int(buffer.mDataByteSize) / MemoryLayout<Int16>.stride
        // One block copy rather than a per-sample loop with a lock acquisition
        // and a bounds check each time round.
        renderer.ringBuffer.read(into: samples, count: sampleCount)
        renderer.gain.apply(to: samples, count: sampleCount,
                            channels: Int(buffer.mNumberChannels))
    }

    return noErr
}

// MARK: - Gain

/// Volume and mute, set from the main thread and applied on the render thread.
///
/// The render thread must never wait on the main thread, so it reads the level
/// with `os_unfair_lock_trylock` and, in the rare buffer where the main thread
/// is mid-store, keeps the level it already had; the next buffer, ten
/// milliseconds later, picks up the new one. An aligned 32-bit load would also
/// never tear on arm64, but a Swift load racing a store is undefined behaviour
/// whatever the instruction does, and a try-lock costs one atomic compare.
///
/// Every change is a linear ramp from the gain playing now to the new one. A
/// step in gain is a step in the waveform, and at full scale that is a click --
/// worst of all for mute, which is a step all the way to zero.
///
/// The ramp is a fixed 10 ms and carries on across buffers, rather than lasting
/// one render buffer: the buffer is as short as the smallest any app on the
/// same output device asks for, and with a browser or a music app holding it
/// at 64 frames a one-buffer ramp is 1.3 ms, short enough to click again.
final class AudioGain {
    /// Frames a change is spread over: 10 ms at the stream's 48 kHz.
    static let rampFrames = 480

    private let lock: UnsafeMutablePointer<os_unfair_lock>
    // Guarded by `lock`.
    private var volumeStorage: Float = 1
    private var mutedStorage = false
    /// Nothing has played since the output started, so there is no level to
    /// ramp from: the first buffer can hold sound already, from an output
    /// slower to start than the cushion lasts, and with the sound muted it was
    /// heard for the length of a ramp.
    private var starting = true

    // Render thread only: the level the last frame played at, where the ramp
    // is heading, and how far it still has to go.
    private var current: Float = 1
    private var target: Float = 1
    private var step: Float = 0
    private var rampLeft = 0

    init() {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    var volume: Float {
        get {
            os_unfair_lock_lock(lock)
            defer { os_unfair_lock_unlock(lock) }
            return volumeStorage
        }
        set {
            // A NaN would reach Int16(_:) as NaN and trap on the render thread.
            let clamped = newValue.isNaN ? 1 : min(max(newValue, 0), 1)
            os_unfair_lock_lock(lock)
            volumeStorage = clamped
            os_unfair_lock_unlock(lock)
        }
    }

    var isMuted: Bool {
        get {
            os_unfair_lock_lock(lock)
            defer { os_unfair_lock_unlock(lock) }
            return mutedStorage
        }
        set {
            os_unfair_lock_lock(lock)
            mutedStorage = newValue
            os_unfair_lock_unlock(lock)
        }
    }

    /// The output is starting, or starting again.
    func startOver() {
        os_unfair_lock_lock(lock)
        starting = true
        os_unfair_lock_unlock(lock)
    }

    /// Scale `count` interleaved samples in place. Render thread only: no
    /// allocation, no blocking, no Objective-C.
    func apply(to samples: UnsafeMutablePointer<Int16>, count: Int, channels: Int) {
        guard count > 0, channels > 0 else { return }
        if os_unfair_lock_trylock(lock) {
            let wanted = mutedStorage ? 0 : volumeStorage
            let first = starting
            starting = false
            os_unfair_lock_unlock(lock)
            if first {
                current = wanted
                target = wanted
                rampLeft = 0
            }
            // A new level mid-ramp starts a fresh ramp from wherever the old
            // one had got to, so a slider drag is followed without a corner.
            if wanted != target {
                target = wanted
                rampLeft = Self.rampFrames
                step = (target - current) / Float(rampLeft)
            }
        }

        if rampLeft == 0 {
            if current == 1 { return }   // full volume: leave the samples bit-exact
            if current == 0 {
                samples.update(repeating: 0, count: count)
                return
            }
        }

        // Per frame, not per sample, so left and right of one frame always
        // get the same gain and the stereo image does not wobble mid-ramp.
        let frames = count / channels
        var index = 0
        for _ in 0..<frames {
            if rampLeft > 0 {
                rampLeft -= 1
                // Land on the target exactly: a rounding error short of 1 or 0
                // would keep the fast paths above from ever applying again.
                current = rampLeft == 0 ? target : current + step
            }
            let gain = min(max(current, 0), 1)
            for _ in 0..<channels {
                samples[index] = Self.scale(samples[index], by: gain)
                index += 1
            }
        }
        // A partial frame cannot happen with whole-frame buffers, but if one
        // did it should play at the level its frame would have.
        while index < count {
            samples[index] = Self.scale(samples[index], by: min(max(current, 0), 1))
            index += 1
        }
    }

    /// With `gain` in 0...1 the product is inside Int16's range, so the
    /// conversion cannot trap; the clamp is there so that stays true.
    @inline(__always)
    private static func scale(_ sample: Int16, by gain: Float) -> Int16 {
        let scaled = (Float(sample) * gain).rounded()
        return Int16(min(max(scaled, -32768), 32767))
    }
}

// MARK: - Ring buffer

/// Interleaved stereo audio waiting to be played, with a bounded backlog.
///
/// Three things this has to get right that the previous version did not.
///
/// **It is shared across threads.** `write` runs on the stream's audio queue and
/// `read` on the CoreAudio HAL's realtime thread. The indices used to be plain
/// `Int`s incremented from both — a data race, and undefined behaviour, whose
/// visible form is a read pointer that drifts permanently out of step with the
/// write pointer and never recovers.
///
/// **The backlog has to be trimmed.** On overrun the old version dropped the
/// *arriving* sample (its comment claimed the opposite). Since the render
/// callback consumes at exactly the device rate and nothing ever drained the
/// buffer, every jitter burst that filled it became permanent latency — a
/// one-way ratchet that saturated at the full capacity of two seconds behind
/// video and stayed there. The host's audio clock and this Mac's output clock
/// are not the same clock, so a backlog left uncorrected only grows.
///
/// **Everything moves in whole frames.** The stream is interleaved L,R,L,R.
/// Writing sample-by-sample meant the buffer could fill part-way through a
/// packet and reject an odd number of samples, which shifts the parity of the
/// interleave for everything after it: left channel out of the right speaker,
/// for the rest of the session.
///
/// A lock on the realtime thread is not ideal. `os_unfair_lock` donates priority
/// so the audio queue cannot leave the IO thread waiting on a descheduled
/// writer, and the critical section is a bounded `memcpy` of at most one buffer.
/// That is a real trade, but the alternative it replaces was undefined
/// behaviour, not a faster correct thing.
final class AudioRingBuffer {
    /// The three levels the backlog is steered by, in milliseconds.
    struct Latency: Equatable {
        /// Held before playback starts, and again after every underrun.
        var prefillMilliseconds: Int
        /// Where a trim brings the backlog back down to.
        var targetMilliseconds: Int
        /// The backlog past which trimming starts.
        var ceilingMilliseconds: Int
        /// Trim a smaller one too, once it has gone unused for a while.
        var settles = false
    }

    private let storage: UnsafeMutablePointer<Int16>
    private let capacity: Int
    private let sampleRate: Int
    private let channels: Int
    /// Backlog to aim for after a trim, and the level that triggers one.
    /// Guarded by `lock`, like everything below that changes: `setLatency`
    /// swaps them on the main thread while `write` and `read` use them.
    private var target: Int
    private var ceiling: Int
    private var settles: Bool

    /// How much sound is played before a backlog is called unused.
    ///
    /// A late clump that leaves the backlog short of the ceiling used to be
    /// kept for as long as the sound went on, up to 120 ms behind the picture
    /// at low latency, since the Mac plays exactly as fast as the PC sends.
    /// Now the least that was waiting over this much sound is looked at: above
    /// the target all that time, it cushioned nothing, and is trimmed away. A
    /// path that goes on clumping dips below the target and keeps it.
    static let settleMilliseconds = 10_000
    private let settleSamples: Int
    /// The least that was waiting after a read, and how much has been played,
    /// since the last look. Under `lock`.
    private var leastWaiting = Int.max
    private var playedSinceLook = 0

    private var head = 0     // next write
    private var tail = 0     // next read
    private var filled = 0

    private let lock: UnsafeMutablePointer<os_unfair_lock>

    /// Whole frames discarded to keep latency bounded, for diagnostics.
    private(set) var framesDropped: UInt64 = 0

    /// Holding playback until `prefill` has arrived. True at the start and
    /// again after every underrun. The host sends nothing at all while the PC
    /// is silent, so every sound used to begin playing from an empty buffer,
    /// and the first late 5 ms packet on Wi-Fi was a click. A short cushion
    /// first costs that much latency once per sound and removes the clicks.
    private var priming = true
    private var prefill: Int
    /// At most this much is trimmed per packet when the buffer runs long, so
    /// drift is corrected a few milliseconds at a time instead of as one
    /// audible 70 ms jump from the ceiling back down to the target.
    private let trimStep: Int

    init(sampleRate: Int = 48000, channels: Int = 2,
         capacityMilliseconds: Int = 500,
         targetMilliseconds: Int = 50,
         ceilingMilliseconds: Int = 120,
         prefillMilliseconds: Int = 25,
         settles: Bool = false) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.settles = settles
        settleSamples = Self.samples(Self.settleMilliseconds, sampleRate: sampleRate, channels: channels)
        capacity = Self.samples(capacityMilliseconds, sampleRate: sampleRate, channels: channels)
        target = Self.samples(targetMilliseconds, sampleRate: sampleRate, channels: channels)
        ceiling = Self.samples(ceilingMilliseconds, sampleRate: sampleRate, channels: channels)
        // Never more cushion than the target the buffer is steered towards.
        prefill = min(Self.samples(prefillMilliseconds, sampleRate: sampleRate, channels: channels),
                      target)
        priming = prefill > 0
        trimStep = Self.samples(2, sampleRate: sampleRate, channels: channels)

        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)

        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())

        // A static is worked out where it is first read, and but for this
        // that was `read`, on the realtime thread: see `idleFlushTicks`.
        _ = Self.idleFlushTicks
    }

    /// Room for far more than ever waits while the sound plays, for the sound
    /// that starts an output: a Bluetooth headset takes a second or two, and
    /// all of what came meanwhile was meant to be heard.
    convenience init(latency: Latency, capacityMilliseconds: Int = 2000) {
        self.init(capacityMilliseconds: capacityMilliseconds,
                  targetMilliseconds: latency.targetMilliseconds,
                  ceilingMilliseconds: latency.ceilingMilliseconds,
                  prefillMilliseconds: latency.prefillMilliseconds,
                  settles: latency.settles)
    }

    private static func samples(_ milliseconds: Int, sampleRate: Int, channels: Int) -> Int {
        let frames = sampleRate * milliseconds / 1000
        return frames * channels
    }

    /// Building the cushion back up, from half of it until it is whole. Under
    /// `lock`.
    ///
    /// The PC's sound clock and this Mac's are never quite the same. With the
    /// Mac's the faster, by a few parts in a hundred thousand, sound that never
    /// stops -- per-app sound arrives as silence between sounds -- drained the
    /// cushion a little at a time, until an ordinary late packet was a gap, and
    /// again a few minutes later: some sixteen an hour at 50 ppm. One frame
    /// more in each packet, where the sound is flattest, makes two milliseconds
    /// a second, forty times what such a clock takes, and nothing else in the
    /// packet is touched. The other way round, `trimming` has always done.
    private var refilling = false
    /// Frames added so, for diagnostics.
    private(set) var framesAdded: UInt64 = 0

    /// Trimming back towards the target, from crossing the ceiling until it
    /// is reached. Under `lock`.
    private var trimming = false
    /// When samples were last read out to the device, in mach time; 0 before.
    /// Under `lock`.
    private var lastPlayed: UInt64 = 0

    /// When samples were last written in, in mach time; 0 before. Under
    /// `lock`.
    private var lastWritten: UInt64 = 0

    /// How long after the last write a sound that never reached the cushion
    /// is played anyway. The host sends a sound's packets, two silent ones,
    /// and then nothing at all, so a click shorter than the cushion sat in
    /// the ring until the next sound arrived and was heard then, glued to its
    /// front. Well past the longest packet (20 ms) and the jitter of a poor
    /// network, so only a sound that has ended is played early: a shorter
    /// wait would start every sound on its first packet, which is the click
    /// the cushion is there to prevent.
    static let idleFlushMilliseconds = 100

    /// `idleFlushMilliseconds` in mach time, worked out once: `read` runs on
    /// the realtime thread and must not ask for the timebase there.
    static let idleFlushTicks: UInt64 = {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return UInt64(idleFlushMilliseconds) * 1_000_000
            * UInt64(timebase.denom) / UInt64(max(timebase.numer, 1))
    }()

    /// Swap the three levels on a live stream.
    ///
    /// Nothing is dropped or held here. The next `write` trims towards a lower
    /// ceiling at the usual few milliseconds per packet, and a larger prefill
    /// applies the next time playback primes; forcing a re-prime now would cut
    /// the sound that is playing to build a cushion nobody had yet missed.
    func setLatency(_ latency: Latency) {
        let newTarget = Self.samples(latency.targetMilliseconds, sampleRate: sampleRate, channels: channels)
        let newCeiling = Self.samples(latency.ceilingMilliseconds, sampleRate: sampleRate, channels: channels)
        let newPrefill = min(Self.samples(latency.prefillMilliseconds, sampleRate: sampleRate, channels: channels),
                             newTarget)
        os_unfair_lock_lock(lock)
        target = newTarget
        ceiling = newCeiling
        prefill = newPrefill
        settles = latency.settles
        // What was seen under the old levels says nothing about these.
        leastWaiting = .max
        playedSinceLook = 0
        os_unfair_lock_unlock(lock)
    }

    /// Whether the sound was being played -- read out to the device, not
    /// merely written in -- within the last `seconds`. CoreAudio stopping the
    /// callback (a sound server restart, a device gone with nothing to fall back
    /// on) leaves writes arriving and nothing read.
    func wasPlayed(within seconds: Double) -> Bool {
        os_unfair_lock_lock(lock)
        let last = lastPlayed
        os_unfair_lock_unlock(lock)
        return Self.isWithin(seconds, of: last)
    }

    /// Whether the device has asked for anything within the last `seconds`.
    func wasAsked(within seconds: Double) -> Bool {
        os_unfair_lock_lock(lock)
        let last = lastAsked
        os_unfair_lock_unlock(lock)
        return Self.isWithin(seconds, of: last)
    }

    /// Whether `last`, in mach time, is less than `seconds` ago; 0 is never.
    private static func isWithin(_ seconds: Double, of last: UInt64) -> Bool {
        guard last > 0 else { return false }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let now = mach_absolute_time()
        // The device may have been given its next samples since.
        guard now > last else { return true }
        return Double(now - last) * Double(timebase.numer) / Double(timebase.denom) / 1e9 < seconds
    }

    /// Forget when the device last read: a new unit has not asked for
    /// anything yet, and must not be judged by the one before it.
    func forgetPlayed() {
        os_unfair_lock_lock(lock)
        lastPlayed = 0
        lastAsked = 0
        os_unfair_lock_unlock(lock)
    }

    /// Whether the device has asked for anything since `startOver` or
    /// `forgetPlayed`, whether or not there was something to give it.
    var wasAsked: Bool {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return lastAsked > 0
    }
    /// When it last did, in mach time; 0 before. Under `lock`.
    private var lastAsked: UInt64 = 0

    /// Started over, and nothing has come to play since.
    var awaitsSound: Bool {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return startingOver && lastPlayed == 0 && filled == 0
    }

    /// The levels in force, in samples, for tests.
    var levels: (prefill: Int, target: Int, ceiling: Int) {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return (prefill, target, ceiling)
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    var available: Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return filled
    }

    func write(_ samples: UnsafeBufferPointer<Int16>) {
        write(samples, now: mach_absolute_time())
    }

    /// Silence for sound that was lost -- unless the device has run out
    /// already and is waiting for the cushion again. The hole has been heard
    /// by then, as the silence the device played meanwhile; writing it in as
    /// well only put everything after it that much later. After 100 ms lost
    /// the sound was 60 ms behind instead of 20, and 40 half a minute on.
    func writeSilence(_ count: Int, now: UInt64 = mach_absolute_time()) {
        guard count > 0 else { return }
        var silence = [Int16](repeating: 0, count: count)
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        // What comes next is still another part of the sound, however quiet it
        // was when it ran dry: the packets that never came say so.
        if priming, filled == 0 { fadesInNext = true; return }
        // Faded into, from the last sample there is, and out of again by the
        // next write: cut off and on, each end of the hole was a click. With
        // nothing left waiting that is the last one played, still behind it.
        // Shaped before it is written: written first, a trim could take the
        // place of the fade, and leave the cut.
        if filled > 0 || sounding {
            let left = Int(storage[(head + capacity - 2) % capacity])
            let right = Int(storage[(head + capacity - 1) % capacity])
            let frames = min(trimStep, count) / 2
            for frame in 0..<frames {
                silence[frame * 2] = Int16(left * (frames - frame - 1) / frames)
                silence[frame * 2 + 1] = Int16(right * (frames - frame - 1) / frames)
            }
        }
        silence.withUnsafeBufferPointer { writeLocked($0, now: now) }
        fadesInNext = true
    }

    /// The last write was silence for a hole. Under `lock`.
    private var fadesInNext = false

    /// Sound made up for what was lost, on the same terms as `writeSilence`.
    /// - Returns: false when the hole has been heard already.
    func writeForLost(_ samples: UnsafeBufferPointer<Int16>) -> Bool {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        if priming, filled == 0 { return false }
        writeLocked(samples, now: mach_absolute_time())
        return true
    }

    /// `now` is mach time; the tests' to give.
    func write(_ samples: UnsafeBufferPointer<Int16>, now: UInt64) {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        writeLocked(samples, now: now)
    }

    /// Call with the lock held.
    private func writeLocked(_ samples: UnsafeBufferPointer<Int16>, now: UInt64) {
        guard let source = samples.baseAddress, !samples.isEmpty else { return }
        lastWritten = now

        // A packet bigger than the whole ring can only be partly kept; keep its
        // newest end, which is what dropping the oldest means at that scale.
        var count = samples.count
        var offset = 0
        if count > capacity {
            offset = count - capacity
            count = capacity
        }

        if filled + count > capacity {
            discardOldest(filled + count - capacity)
        }

        let packet = source.advanced(by: offset)
        let start = head
        // Running low while it plays: one frame more than arrived, until the
        // cushion is back. See `refilling`.
        if priming || filled >= prefill {
            refilling = false
        } else if filled < prefill / 2 {
            refilling = true
        }
        if refilling, channels == 2, filled + count + 2 <= capacity,
           let at = Self.flattestFrame(packet, frames: count / 2) {
            append(packet, count: (at + 1) * 2)
            withUnsafeTemporaryAllocation(of: Int16.self, capacity: 2) { between in
                for channel in 0..<2 {
                    between[channel] = Int16((Int(packet[at * 2 + channel])
                                              + Int(packet[(at + 1) * 2 + channel])) / 2)
                }
                append(between.baseAddress!, count: 2)
            }
            append(packet.advanced(by: (at + 1) * 2), count: count - (at + 1) * 2)
            framesAdded &+= 1
        } else {
            append(packet, count: count)
        }
        if fadesInNext {
            fadesInNext = false
            let frames = min(trimStep, count) / 2
            for frame in 0..<frames {
                for channel in 0..<2 {
                    let at = (start + frame * 2 + channel) % capacity
                    storage[at] = Int16(Int(storage[at]) * (frame + 1) / frames)
                }
            }
        }

        // Correct drift continuously rather than only at saturation, and
        // gently: a couple of milliseconds per packet until back at target --
        // all the way back. Trimmed only while over the ceiling, it stopped a
        // trim below it, and with the Mac playing as fast as the PC sends,
        // stayed there: one clump of Wi-Fi left the sound 120 ms behind the
        // picture for the rest of the stream. A backlog past twice the ceiling
        // is not drift -- the Mac stalled, or a burst arrived at once -- and
        // goes straight back to the target.
        //
        // Nor is what gathers while the output starts after a rest: it is the
        // beginning of a sound, all of which was meant to be heard. Kept until
        // the device reads, and then caught up with a little at a time.
        if startingOver, lastPlayed == 0 { return }
        if filled > ceiling { trimming = true }
        if trimming {
            if filled > 2 * ceiling, !startingOver {
                discardOldest(filled - target, blending: true)
            } else if filled > target {
                // Two fifths of what came, while a slow start is caught up
                // with: two milliseconds of each long packet left the sound
                // behind the picture for up to twenty seconds.
                let step = startingOver ? max(trimStep, count * 2 / 5) : trimStep
                discardOldest(min(filled - target, step), blending: true)
            }
            if filled <= target { trimming = false }
        }
        if filled <= ceiling, !trimming { startingOver = false }
    }

    /// See `write`. Under `lock`.
    private var startingOver = false

    /// The output starts after a rest: what is still here is the silence it
    /// ended with, and what was read before says nothing of a stall after.
    /// - Parameter afterRest: sound is only now on its way. Otherwise it has
    ///   been coming all along, and does not pile up while a device is slow
    ///   to take it.
    func startOver(afterRest: Bool = true) {
        os_unfair_lock_lock(lock)
        tail = head
        filled = 0
        priming = prefill > 0
        trimming = false
        refilling = false
        leastWaiting = .max
        playedSinceLook = 0
        lastPlayed = 0
        lastAsked = 0
        fadesInNext = false
        sounding = false
        brokeOffAt = 0
        fadeInLeft = 0
        fadeOutLeft = 0
        startingOver = afterRest
        os_unfair_lock_unlock(lock)
    }

    /// Copy in what is known to fit. Call with the lock held.
    private func append(_ source: UnsafePointer<Int16>, count: Int) {
        let first = min(count, capacity - head)
        storage.advanced(by: head).update(from: source, count: first)
        if count > first {
            storage.update(from: source.advanced(by: first), count: count - first)
        }
        head = (head + count) % capacity
        filled += count
    }

    /// The frame of a stereo packet after which one more is heard least: where
    /// both channels change least to the next. Nil for a packet too short to
    /// have a next.
    static func flattestFrame(_ packet: UnsafePointer<Int16>, frames: Int) -> Int? {
        guard frames >= 2 else { return nil }
        var best = 0
        var least = Int.max
        for frame in 0..<(frames - 1) {
            let step = max(abs(Int(packet[frame * 2 + 2]) - Int(packet[frame * 2])),
                           abs(Int(packet[frame * 2 + 3]) - Int(packet[frame * 2 + 1])))
            if step < least {
                least = step
                best = frame
                if step == 0 { break }
            }
        }
        return best
    }

    // Joining up a sound that breaks off as the ring runs dry, and goes on
    // once the cushion is back: over 2 ms each way, where a cut to silence
    // and back was a click each time. All under `lock`.

    /// Something has been read out since the ring last ran dry.
    private var sounding = false
    /// How loud it was over the last 2 ms before it ran dry, or 0 when it had
    /// ended by then.
    private var brokeOffAt = 0
    /// Above this it was still sounding, however long ago. Opus leaves a
    /// trace of a sound that stops short, mostly well below it; one above
    /// only softens the first 2 ms of the next sound.
    static let stillSounding = 512
    /// Frames left of the fade in, and of the one out from `fadeOutFrom`.
    private var fadeInLeft = 0
    private var fadeOutLeft = 0
    private var fadeOutFrom: (left: Int, right: Int) = (0, 0)

    /// The ring has run dry: fade out from the last frame read, which is
    /// still there behind `tail`. Call with the lock held.
    private func breakOff() {
        guard sounding, channels == 2 else { return }
        sounding = false
        fadeOutFrom = (Int(storage[(tail + capacity - 2) % capacity]),
                       Int(storage[(tail + capacity - 1) % capacity]))
        fadeOutLeft = trimStep / 2
        brokeOffAt = 0
        for back in 1...trimStep {
            brokeOffAt = max(brokeOffAt, abs(Int(storage[(tail + capacity - back) % capacity])))
        }
        if brokeOffAt <= Int(AudioRenderer.silence) { brokeOffAt = 0 }
    }

    /// Apply the fades to what goes to the device: `take` samples of sound
    /// and silence after them. Call with the lock held.
    private func fade(_ out: UnsafeMutablePointer<Int16>, take: Int, count: Int) {
        guard fadeInLeft > 0 || fadeOutLeft > 0, channels == 2 else { return }
        let length = trimStep / 2
        var at = 0
        while at + 1 < take, fadeInLeft > 0 {
            for side in at...(at + 1) {
                out[side] = Int16(Int(out[side]) * (length - fadeInLeft + 1) / length)
            }
            fadeInLeft -= 1
            at += 2
        }
        // From where the sound ended, if it ended just now; under the start
        // of the next one, if that came back before the fade was over.
        at = sounding ? 0 : take
        while at + 1 < count, fadeOutLeft > 0 {
            fadeOutLeft -= 1
            out[at] = Int16(clamping: Int(out[at]) + fadeOutFrom.left * fadeOutLeft / length)
            out[at + 1] = Int16(clamping: Int(out[at + 1]) + fadeOutFrom.right * fadeOutLeft / length)
            at += 2
        }
    }

    /// How much has to have arrived before playback starts, for a device that
    /// asks for `read` at a time.
    static func primedAt(prefill: Int, read: Int, ceiling: Int) -> Int {
        min(prefill + (read > prefill ? read : 0), ceiling)
    }

    /// Fill `destination`, padding with silence on underrun.
    func read(into destination: UnsafeMutablePointer<Int16>, count: Int) {
        read(into: destination, count: count, now: mach_absolute_time())
    }

    /// `now` is mach time; the tests' to give.
    func read(into destination: UnsafeMutablePointer<Int16>, count: Int, now: UInt64) {
        guard count > 0 else { return }
        os_unfair_lock_lock(lock)
        lastAsked = max(now, 1)
        // A device that asks for more at a time than the cushion holds would
        // drain it in one read and prime again, over and over, and the sound
        // broke up for the whole session: the cushion is a whole read past it.
        // Never past the ceiling, above which the ring trims itself: a cushion
        // it can never reach would keep the sound primed, and silent, for good.
        if priming && filled >= Self.primedAt(prefill: prefill, read: count, ceiling: ceiling) {
            priming = false
        }
        // Or nothing more is coming: the sound was shorter than the cushion.
        // See `idleFlushMilliseconds`. What is left after it underruns on
        // this read or the next, and the line below primes again.
        if priming && filled > 0 && now > lastWritten
            && now - lastWritten >= Self.idleFlushTicks {
            priming = false
        }
        let take = priming ? 0 : min(count, filled)
        let ranDry = !priming && take < count
        if ranDry { priming = true }   // underrun: re-cushion
        if take > 0 {
            let first = min(take, capacity - tail)
            destination.update(from: storage.advanced(by: tail), count: first)
            if take > first {
                destination.advanced(by: first).update(from: storage, count: take - first)
            }
            tail = (tail + take) % capacity
            filled -= take
            sounding = true
            // Not after a pause that followed next to nothing: that is another
            // sound, whose first instant is its own, and what was left of the
            // one before only its trace (`stillSounding`). A loud one cut off
            // goes on however long the network took.
            if brokeOffAt > 0 {
                if brokeOffAt > Self.stillSounding
                    || now > lastPlayed && now - lastPlayed < Self.idleFlushTicks {
                    fadeInLeft = trimStep / 2
                }
                brokeOffAt = 0
            }
            lastPlayed = now
            leastWaiting = min(leastWaiting, filled)
            playedSinceLook += take
            if playedSinceLook >= settleSamples {
                // The next writes trim it, a little at a time.
                if settles && leastWaiting > target { trimming = true }
                leastWaiting = .max
                playedSinceLook = 0
            }
        }
        if take < count {
            destination.advanced(by: take).update(repeating: 0, count: count - take)
        }
        if ranDry { breakOff() }
        fade(destination, take: take, count: count)
        os_unfair_lock_unlock(lock)
    }

    /// Drop the oldest audio, always in whole frames so the L,R interleave keeps
    /// its parity. Call with the lock held.
    /// - Parameter blending: fade from what is dropped into what is kept. Cut
    ///   out as it was, two milliseconds left a step in the wave where the
    ///   ends met: a click, with every packet until the backlog was gone.
    private func discardOldest(_ samples: Int, blending: Bool = false) {
        var amount = samples
        if amount % 2 != 0 { amount += 1 }   // round up to a whole frame
        amount = min(amount, filled)
        amount -= amount % 2                  // and stay on the frame boundary
        guard amount > 0 else { return }
        if blending { blendDropped(amount) }
        tail = (tail + amount) % capacity
        filled -= amount
        framesDropped &+= UInt64(amount / 2)
    }

    /// Fade the start of what is kept in from the start of the `dropped`
    /// samples before it. The first frame kept is then the first one dropped,
    /// which is what comes next after the last one played -- so a second trim
    /// before the device has read joins up as well. Call with the lock held.
    private func blendDropped(_ dropped: Int) {
        let frames = min(trimStep, dropped, filled - dropped) / 2
        guard frames > 1 else { return }
        for frame in 0..<frames {
            for channel in 0..<2 {
                let from = (tail + frame * 2 + channel) % capacity
                let to = (from + dropped) % capacity
                storage[to] = Int16((Int(storage[from]) * (frames - frame)
                                     + Int(storage[to]) * frame) / frames)
            }
        }
    }
}
