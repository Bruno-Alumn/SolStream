// MediaClient.swift — the Mac's end of an SMT/1 session.
//
// One UDP socket, four jobs: take video apart and hand it to the decoder, play
// the audio, send input, and tell the host what arrived. It replaces the entire
// GameStream client path -- the RTSP setup, the ENet control channel, the
// Reed-Solomon FEC and the certificate factory -- with a socket and a key
// schedule that were agreed on a channel both ends had already authenticated.
//
// THIS SIDE SPEAKS FIRST. The host learns where to send video from a packet
// that authenticated, never from one that merely arrived: a host that starts
// streaming at whatever address spoke to it is a reflector. It also means NAT
// and the Mac's firewall see an outbound packet before an inbound one, which is
// what makes this work without a port forward.

import Foundation
import CryptoKit
import Darwin
import SolStreamLogging

public final class MediaClient {

    public struct Stats: Sendable {
        /// 0 until the first pong.
        public var rttMs: Double = 0
        public var framesComplete: UInt64 = 0
        /// Lost for good: the host was not asked for the rest of it, or it
        /// did not come in time.
        public var framesDamaged: UInt64 = 0
        /// Pictures the host was asked to send some of again, and those that
        /// made whole. Both zero with a host that predates it.
        public var framesAsked: UInt64 = 0
        public var framesRepaired: UInt64 = 0
        /// Times the host was asked for a keyframe, the opening one included.
        public var keyframesAsked: UInt64 = 0
        public var datagramsReceived: UInt64 = 0
        public var bytesReceived: UInt64 = 0
        public var audioPackets: UInt64 = 0

        /// The round trip as the keyframe repeat takes it: before the first
        /// pong `rttMs` reads 0, and the path is unknown rather than short.
        var roundTrip: KeyframeHold.RoundTrip { rttMs > 0 ? .measured(rttMs) : .unmeasured }
    }

    /// A complete coded picture, in Annex B, and whether it is a keyframe.
    public var onVideo: ((Data, Bool) -> Void)?
    /// One packet of the host's sound: PCM or Opus, as its format byte says.
    public var onAudio: ((SMTAudioPacket) -> Void)?
    public var onStats: ((Stats) -> Void)?
    /// What the PC says is wrong at its end, whenever that changes; nothing is
    /// until the first call. On the receive thread.
    public var onHostConditions: ((HostConditions) -> Void)?
    /// The PC has let go of every key and button this side held, having heard
    /// nothing from here for too long, and hears it again. On the receive
    /// thread.
    public var onHostLetGo: (() -> Void)?
    /// Called when the session gives up: the host stopped answering.
    public var onEnded: ((EndReason) -> Void)?

    /// Why a stream ended by itself: the host said so, it went quiet, or not
    /// one datagram from it ever arrived.
    public enum EndReason: Equatable { case hostEnded, silent, neverHeard }

    /// What five seconds of silence are called. A session that never heard
    /// the host ended like one that had been streaming and went quiet, and
    /// the two want different advice: nothing at all arriving, over a control
    /// connection that works, is most often the media port being blocked.
    static func silenceReason(datagramsReceived: UInt64) -> EndReason {
        datagramsReceived == 0 ? .neverHeard : .silent
    }

    /// Whether a datagram from the host has ever arrived and opened with this
    /// session's key. Any thread.
    public var hasHeardHost: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stats.datagramsReceived > 0
    }

    /// How long the host has been silent, in seconds: it says something ten
    /// times a second, whether or not there is a picture to send. Zero when
    /// not running, and before it has ever been heard. Any thread.
    public var silentFor: TimeInterval {
        stateLock.lock()
        let heard = stats.datagramsReceived > 0 && running ? lastHeardAt : nil
        stateLock.unlock()
        return heard.map { Self.millis(since: $0) / 1000 } ?? 0
    }

    /// Why `start()` returned false, for words that say what to do: a name
    /// that does not resolve is not an address with no IPv4, and neither is
    /// "quit and reopen SolStream".
    public enum StartFailure: Equatable { case unresolved, noIPv4, socket, noRoute }
    public private(set) var startFailure: StartFailure?

    private let host: String
    private let port: UInt16
    private let toHost: SMTDirection
    private let fromHost: SMTDirection
    private let sessionTag: UInt8

    private var window = SMTReplayWindow()
    private let reassembler: VideoReassembler
    /// What the host said it is sending, from the `media open` reply.
    public let videoCodec: VideoCodec

    private var fd: Int32 = -1
    private var receiveThread: Thread?
    /// Guarded by `stateLock`. Read it through `isRunning`, never directly from
    /// another thread: it is written by whichever of the three threads notices
    /// the session ending first.
    private var running = false
    /// Whether the teardown below has already been performed. Guarded by
    /// `stateLock`, and separate from `running` on purpose: `running` is cleared
    /// by whichever thread notices the session ending, and `stop()` used to take
    /// that as "somebody else has cleaned up" when nobody had.
    private var tornDown = false
    private let sendLock = NSLock()
    /// Send error throttling, guarded by `sendLock`. A network failure can make
    /// every input datagram fail; log the first and then at most one per 10 s.
    private var lastSendError: Int32 = 0
    private var lastSendErrorLog = Date.distantPast
    private let stateLock = NSLock()
    /// Held for the whole of `stop()`, so a caller that arrives while the
    /// session is tearing itself down waits for it rather than being told the
    /// socket is closed while the receive thread is still inside it.
    private let teardownLock = NSLock()
    /// Signalled by the receive thread as it leaves, so `stop()` can be sure
    /// nothing is inside the socket before the descriptor is closed.
    private let receiveFinished = DispatchSemaphore(value: 0)

    private var stats = Stats()
    /// The reassembler's `lastCompleteFrame`, mirrored under `stateLock` so the
    /// feedback packet can report it without reaching across a thread.
    private var lastCompleteFrame: UInt32 = 0
    private var startedAt = DispatchTime.now().uptimeNanoseconds
    private var lastHeardAt: UInt64 = 0
    /// When the reassembler was last given a chance to retire a picture that
    /// will never complete. Receive-thread only, so it needs no lock.
    private var lastTickAt: UInt64 = 0
    /// As the host last said. Receive-thread only, so it needs no lock.
    private var hostConditions: HostConditions = []
    /// The same, of `onHostLetGo`.
    private var lettingsGo: UInt16 = 0

    // Input: sequence numbers, the unacknowledged tail, and the repeat timer.
    private var nextSeq: UInt32 = 1
    private var unacked: [(seq: UInt32, blob: Data)] = []
    private var inputAck: UInt32 = 0
    private var lastInputSentAt: UInt64 = 0
    /// When each event still carried was first kept beyond the newest ones,
    /// or past a give-up, by sequence; see `inputBatch`. Guarded by
    /// `stateLock`.
    private var inputKeptSince: [UInt32: UInt64] = [:]

    private var needKeyframe = false
    /// Set by damage, cleared by the IDR that repairs it. While it is set,
    /// P-frames are not decoded: each one references the picture that never
    /// arrived, and decoding them smears the damage across the window --
    /// worst on text, which is most of what a desktop application is. The
    /// last good picture stays on screen instead, for the round trip an IDR
    /// takes. And the request is repeated until one arrives, because a
    /// keyframe request is one datagram on the same lossy link. Guarded by
    /// `stateLock`; the rule itself is in KeyframeHold.swift.
    private var hold = KeyframeHold()
    private var timer: DispatchSourceTimer?
    private let timerQueue = DispatchQueue(label: "solstream.media.timer")

    /// - Parameter resendsVideo: the host's `media open` reply said it sends
    ///   lost video again. Without it nothing is asked for and a damaged
    ///   picture costs a keyframe, as with every host before.
    public init(keys: MediaKeys, host: String, port: UInt16, videoCodec: VideoCodec = .h264,
                resendsVideo: Bool = false) {
        self.host = host
        self.port = port
        self.videoCodec = videoCodec
        self.reassembler = VideoReassembler(codec: videoCodec, repairs: resendsVideo)
        self.toHost = SMTDirection(key: keys.clientToHost, fixed: keys.fixedClientToHost)
        self.fromHost = SMTDirection(key: keys.hostToClient, fixed: keys.fixedHostToClient)
        self.sessionTag = keys.sessionTag

        reassembler.onPicture = { [weak self] picture in
            guard let self else { return }
            self.stateLock.lock()
            self.stats.framesComplete = self.reassembler.complete
            // Here as well as on damage: a picture an IDR made unnecessary is
            // counted without being reported.
            self.stats.framesDamaged = self.reassembler.damaged
            self.stats.framesRepaired = self.reassembler.repaired
            self.lastCompleteFrame = picture.frameId
            let verdict = self.hold.picture(frameId: picture.frameId, isIdr: picture.isIdr,
                                            now: DispatchTime.now().uptimeNanoseconds)
            if verdict == .holdAndAsk { self.needKeyframe = true }
            self.stateLock.unlock()
            if verdict == .holdAndAsk {
                self.sendFeedback()
                Log.debug("[media] frame \(picture.frameId) does not follow the last one "
                          + "decoded; asking for a keyframe")
            }
            guard verdict == .decode else { return }
            self.onVideo?(picture.bytes, picture.isIdr)
        }
        reassembler.onDamaged = { [weak self] frameId in
            guard let self else { return }
            self.stateLock.lock()
            self.stats.framesDamaged = self.reassembler.damaged
            let verdict = self.hold.damaged(frameId: frameId,
                                            now: DispatchTime.now().uptimeNanoseconds)
            // Only for a request going out now. This used to be set for every
            // report but an ignored one, and a lost run reports each picture
            // in it: the first asked at once, the rest set the flag again, and
            // the next feedback tick asked a second time -- one the host could
            // act on over a slow path, for a second full IDR. A request that
            // is lost is repeated by `reaskDue`.
            if verdict == .holdAndAsk { self.needKeyframe = true }
            self.stateLock.unlock()
            switch verdict {
            case .ignore:
                Log.debug("[media] frame \(frameId) never completed; a keyframe after "
                          + "it, decoded or on its way, already repairs it")
            case .holdAndAsk:
                // Now, from this thread, not on the next 50 ms feedback tick:
                // the tick added up to half a frame-period of recovery on top
                // of the damage itself. Once per burst -- a lost run reports
                // every frame in it, and the host takes one request per 200 ms
                // anyway.
                self.sendFeedback()
                Log.debug("[media] frame \(frameId) never completed; asking for a keyframe")
            case .hold, .decode:
                Log.debug("[media] frame \(frameId) never completed; a keyframe is "
                          + "already asked for")
            }
        }
        reassembler.onMissing = { [weak self] ranges in
            guard let self else { return }
            self.stateLock.lock()
            self.stats.framesAsked = self.reassembler.asked
            self.stateLock.unlock()
            for request in VideoRepair.requests(ranges) { self.sendRaw(request) }
        }
        reassembler.onIdrFragment = { [weak self] frameId in
            guard let self else { return }
            self.stateLock.lock()
            self.hold.idrArriving(frameId: frameId, now: DispatchTime.now().uptimeNanoseconds)
            self.stateLock.unlock()
        }
    }

    deinit { stop() }

    // MARK: - Lifetime

    public func start() -> Bool {
        // Resolve the name. This used to be `inet_pton`, which accepts a dotted
        // quad and nothing else, so connecting to a host by name never produced
        // a single frame -- and did it silently, because the agent channel gets
        // there first and it uses Network.framework, which resolves names
        // perfectly well. Everything looked connected: the channel was up, the
        // host agreed a key and started capturing, and the only symptom was a
        // window that stayed on "Waiting for video" for ever.
        //
        // IPv4 only, deliberately. The socket below is AF_INET, the packet path
        // is a `sockaddr_in` throughout and the host's own sender is IPv4, so an
        // AAAA answer is of no use here -- better to say so than to connect to
        // an address nothing will ever send from.
        //
        // getaddrinfo blocks, and start() is called on the main thread. That is
        // survivable because the agent channel has already reached this same
        // host by this same name moments ago, so the answer is one the resolver
        // has just been given rather than one it has to go and find.
        var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_DGRAM,
                             ai_protocol: IPPROTO_UDP, ai_addrlen: 0, ai_canonname: nil,
                             ai_addr: nil, ai_next: nil)
        var resolved: UnsafeMutablePointer<addrinfo>?
        // The service is the port as a number, so the resolver fills in
        // `sin_port` as well and there is nothing left to set by hand.
        let resolution = getaddrinfo(host, String(port), &hints, &resolved)
        guard resolution == 0, let first = resolved else {
            Log.error("[media] cannot resolve \(host): "
                      + String(cString: gai_strerror(resolution)))
            startFailure = .unresolved
            return false
        }
        defer { freeaddrinfo(resolved) }

        var address = sockaddr_in()
        var haveAddress = false
        var candidate: UnsafeMutablePointer<addrinfo>? = first
        while let entry = candidate, !haveAddress {
            if entry.pointee.ai_family == AF_INET, let raw = entry.pointee.ai_addr,
               entry.pointee.ai_addrlen >= socklen_t(MemoryLayout<sockaddr_in>.size) {
                address = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee
                }
                haveAddress = true
            }
            candidate = entry.pointee.ai_next
        }
        guard haveAddress else {
            Log.error("[media] \(host) resolved, but to no IPv4 address; "
                      + "this transport cannot use the result")
            startFailure = .noIPv4
            return false
        }

        fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            Log.error("[media] no UDP socket: \(String(cString: strerror(errno)))")
            startFailure = .socket
            return false
        }
        Self.refuseSIGPIPE(fd)
        var receiveBuffer: Int32 = 4 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receiveBuffer,
                   socklen_t(MemoryLayout<Int32>.size))
        // A 200 ms receive timeout, so the thread can retire timed-out
        // assemblies and notice a stop even while nothing is arriving.
        var timeout = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))

        // connect() on a datagram socket: send() needs no address, and recv()
        // will not hand us a packet from anywhere else -- which removes a whole
        // class of off-path injection before the AEAD is even asked.
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            Log.error("[media] connect failed: \(String(cString: strerror(errno)))")
            startFailure = .noRoute
            close(fd)
            fd = -1
            return false
        }

        // Under the lock, like every other write to it, and clearing `tornDown`
        // with it. `tornDown` is what gates `stop()`, and a client restarted
        // without clearing it was a session `stop()` returned from at its first
        // line: socket open, timer firing every 10 ms, receive thread parked in
        // `recv`, for the life of the process. Nothing does that today — every
        // session builds a fresh MediaClient — but the invariant belongs here
        // rather than in the knowledge of the callers.
        stateLock.lock()
        running = true
        tornDown = false
        startedAt = DispatchTime.now().uptimeNanoseconds
        lastHeardAt = startedAt
        stateLock.unlock()

        let thread = Thread { [weak self] in self?.receiveLoop() }
        thread.name = "solstream.media.receive"
        thread.qualityOfService = .userInteractive
        thread.start()
        receiveThread = thread

        sendPing()
        // And the first keyframe request straight after it, rather than on the
        // first feedback tick or once a P-frame has shown the decoder it has
        // nothing to start from. See `KeyframeHold.holding`. Before the timer
        // starts, so it is this request and not the timer's.
        stateLock.lock()
        let askNow = hold.reaskDue(now: DispatchTime.now().uptimeNanoseconds,
                                   roundTrip: .unmeasured)
        if askNow { needKeyframe = true }
        stateLock.unlock()
        if askNow { sendFeedback() }
        startTimer()
        Log.info("[media] streaming from \(host):\(port)")
        return true
    }

    /// End the session and close the socket, in an order that cannot hand the
    /// descriptor to somebody else while a thread is still inside it.
    ///
    /// THE OLD ORDER WAS UNSAFE, and ThreadSanitizer says so on every run:
    /// `close(fd)` from the main thread while the receive thread sat between
    /// `while running` and `recv(fd, …)`. A closed descriptor number is handed
    /// straight back out by the kernel, and this process opens sockets while a
    /// session is ending — the agent channel reconnects, the next session binds
    /// its own — so the loser of that race does not get an error, it reads
    /// somebody else's socket. Hard to hit and impossible to diagnose.
    ///
    /// So: stop the clock, make sure no timer handler is still in flight, then
    /// `shutdown` — which wakes `recv` WITHOUT freeing the number — then wait
    /// for the receive thread to actually leave, and only then close.
    ///
    /// The gate at the top is `tornDown`, not `running`. It was `running`, and
    /// that quietly turned this whole function into a no-op for the two ways a
    /// session ends by itself -- a BYE from the host, and the silence watchdog
    /// -- because both clear `running` where they stand. The socket, the timer
    /// and the receive thread survived every such session for the life of the
    /// process. See `endedByItself` below.
    public func stop() {
        teardownLock.lock()
        defer { teardownLock.unlock() }
        stateLock.lock()
        guard !tornDown else { stateLock.unlock(); return }
        tornDown = true
        running = false
        stateLock.unlock()

        timer?.cancel()
        timer = nil
        // A cancelled DispatchSourceTimer may still have a handler running. Its
        // handlers run on this queue, so a barrier here is what makes "no more
        // sends" true rather than likely.
        timerQueue.sync {}

        sendRaw(Data([SMT.typeBye]))

        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
        }
        // Bounded: the loop's own receive timeout is 200 ms, so a second is
        // several chances to notice.
        //
        // Missing that deadline used to mean abandoning the descriptor for the
        // life of the process -- a leak per session, taken deliberately because
        // hanging the main thread on a socket that will not wake is worse, and
        // closing it under a thread that is still inside `recv` hands the
        // number straight back out to the next socket this process opens.
        //
        // Neither is necessary. The descriptor goes to a thread of its own that
        // does the waiting the caller could not afford, and closes it whenever
        // the receive thread finally leaves. `fd` is cleared first, so nothing
        // here sends into it in the meantime, and the closure holds only the
        // number and the semaphore -- not `self` -- so this client is free to
        // be deallocated while that thread is still waiting.
        if receiveThread != nil {
            if receiveFinished.wait(timeout: .now() + 1.0) == .timedOut {
                Log.error("[media] the receive thread did not stop within a "
                          + "second; closing its socket from a separate thread "
                          + "once it does")
                sendLock.lock()
                let stranded = fd
                fd = -1
                sendLock.unlock()
                receiveThread = nil
                let finished = receiveFinished
                // A Thread rather than a global queue: this waits without a
                // deadline, and a libdispatch worker blocked indefinitely is
                // one taken out of a pool the rest of the app shares.
                let closer = Thread {
                    finished.wait()
                    if stranded >= 0 { close(stranded) }
                }
                closer.name = "solstream.media.close"
                closer.qualityOfService = .utility
                closer.start()
                return
            }
            receiveThread = nil
        }
        sendLock.lock()
        let toClose = fd
        fd = -1
        sendLock.unlock()
        if toClose >= 0 {
            close(toClose)
        }
    }

    /// The session ended without anybody here asking: the host said BYE, or the
    /// watchdog gave up on a host that had gone quiet.
    ///
    /// Both paths used to set `running = false` and call `onEnded`, and that was
    /// all. `stop()` arriving afterwards found `running` already false and
    /// returned at its first line, so the socket stayed open, the 10 ms timer
    /// kept firing into it and the receive thread kept sitting in `recv` — one
    /// set of each, per session, until the app quit.
    ///
    /// Neither caller can do the teardown where it stands. The watchdog runs on
    /// `timerQueue` and `stop()` does `timerQueue.sync {}`, which from that
    /// queue is an immediate self-deadlock; the BYE is handled on the receive
    /// thread, and `stop()` waits for that thread to leave `recv`, which it
    /// cannot do while it is standing inside `stop()`. So `running` is cleared
    /// here — that is what gets both of them to unwind — and the teardown goes
    /// somewhere neither of them is. `onEnded` fires after it, so by the time
    /// anyone hears the session ended, it has actually finished ending.
    private func endedByItself(_ reason: EndReason) {
        stateLock.lock()
        guard running else { stateLock.unlock(); return }
        running = false
        stateLock.unlock()
        // Strong on purpose: this client has to outlive its own teardown, and
        // nothing else is holding it up while the callback runs.
        DispatchQueue.global(qos: .userInitiated).async {
            self.stop()
            self.onEnded?(reason)
        }
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running
    }

    public func requestKeyframe() {
        stateLock.lock()
        needKeyframe = true
        stateLock.unlock()
    }

    /// The decoder can do nothing until an IDR: it has no parameter sets, or a
    /// failure took its reference pictures with it. Hold P-frames back from it
    /// as for damage, and ask now.
    ///
    /// `requestKeyframe` used to be all it had. That set a flag for the next
    /// feedback tick and held nothing back, so every P-frame until the IDR went
    /// on into a decoder that could only fail on it.
    /// Whether a keyframe request is queued for the next feedback packet; for tests.
    var hasPendingKeyframeRequest: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return needKeyframe
    }

    public func holdUntilKeyframe() {
        stateLock.lock()
        let verdict = hold.lostReference(now: DispatchTime.now().uptimeNanoseconds)
        if verdict == .holdAndAsk { needKeyframe = true }
        stateLock.unlock()
        if verdict == .holdAndAsk { sendFeedback() }
    }

    // MARK: - Sending

    /// A send on `fd` once it is shut fails with EPIPE rather than killing
    /// the process. `stop()` shuts the socket while the receive thread may
    /// still answer a packet, and input may still be going out: each of those
    /// sends raised SIGPIPE, whose default is to end the app on the spot, with
    /// no crash report -- SolStream quit as a stream stopped or restarted.
    public static func refuseSIGPIPE(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Seal and send, with the descriptor held for the whole of it.
    ///
    /// `fd` used to be read outside this lock while `stop()` was free to close it
    /// from another thread — and `stop()` genuinely does run elsewhere, because
    /// `endedByItself` hands it to a global queue. So the main thread could read a
    /// live descriptor, lose the race, and then `send()` into a number the kernel
    /// had already handed back out to the next socket this process opened: the
    /// agent channel reconnecting, or the next session's own. That is not an
    /// error the caller sees, it is a datagram delivered somewhere else.
    ///
    /// `stop()` therefore sends its BYE before it takes this lock to clear `fd`,
    /// and never while holding it — NSLock is not recursive.
    private func sendRaw(_ plaintext: Data) {
        sendLock.lock()
        defer { sendLock.unlock() }
        guard fd >= 0 else { return }
        guard let datagram = SMTPacket.seal(plaintext, direction: toHost,
                                            sessionTag: sessionTag) else { return }
        // errno read inside the closure, straight after the call: once the
        // closure has returned the runtime is free to overwrite it.
        let (sent, error) = datagram.withUnsafeBytes { raw in
            (Darwin.send(fd, raw.baseAddress, raw.count, 0), errno)
        }
        if sent < 0 {
            let now = Date()
            if error != lastSendError || now.timeIntervalSince(lastSendErrorLog) > 10 {
                Log.error("[media] send failed: \(String(cString: strerror(error))) (\(error))")
                lastSendError = error
                lastSendErrorLog = now
            }
        }
    }

    private func sendPing() {
        var packet = Data([SMT.typePing])
        packet.append(SMTPacket.be(nowMicros(), 8))
        sendRaw(packet)
    }

    /// Queue one input event. The datagram carries it plus the unacknowledged
    /// tail, so a single loss costs nothing; see `inputBatch`.
    public func sendInput(_ blob: Data) {
        guard isRunning, blob.count >= 2 else { return }
        stateLock.lock()
        let seq = nextSeq
        nextSeq &+= 1
        unacked.append((seq, blob))
        let now = DispatchTime.now().uptimeNanoseconds
        let out = Self.inputBatch(unacked, keptSince: inputKeptSince, now: now)
        unacked = out.unacked
        inputKeptSince = out.keptSince
        lastInputSentAt = now
        stateLock.unlock()
        sendInputBatch(out.batch, whole: out.whole)
    }

    /// How many of the newest events every input datagram carries.
    static let inputWindow = 8
    /// How many of the newest events are kept for the host to acknowledge,
    /// beside those still owed.
    static let inputTail = 32

    /// What an input datagram carries, and what of the unacknowledged input
    /// is kept for the next one.
    ///
    /// The newest `inputWindow` events, behind what is still owed from before
    /// them -- how each key, each button and the pointer now stand, see
    /// `SMTInput.stillOwed`. That used to be carried only while it was among
    /// the newest eight, and kept only while it was among the newest
    /// thirty-two, and a mouse sends a hundred moves a second: let go of W in
    /// a network gap while still aiming, and W-up was gone from every
    /// datagram, then from this Mac, before the gap was over. The host never
    /// heard it, and the character walked on until W was pressed again; press
    /// the button and drag, and the PC saw only the pointer move. Now each is
    /// carried for `owedNanos` from when it first fell behind the newest
    /// events -- not for ever, because one the host already has goes
    /// unacknowledged for as long as some older event it never got holds its
    /// acknowledgement back -- and is kept until then, however much input
    /// comes after it.
    ///
    /// Between the two, any other key, button or text (`SMTInput.isSaidOnce`)
    /// is carried for `saidNanos` while it is in the tail, so that a click the
    /// mouse moves on from at once is not lost to eight moves either.
    ///
    /// And nothing goes without what it needs, however old that is: the
    /// Control a C was pressed under, the place a button was pressed at. See
    /// `SMTInput.withNeeds`.
    ///
    /// In sequence order, and cut to one datagram: it fits with room to spare,
    /// thirty-two events being some four hundred bytes, and one for every key
    /// on a keyboard about a thousand more. Should it ever not -- a text event
    /// can be 260 bytes -- the oldest of what is not still owed goes, with
    /// what only it needed, and does not come back: sent once there is room
    /// again, text would land behind what was typed after it. Then, for a host
    /// that acknowledges nothing for minutes, what the rest needed, and the
    /// oldest of that rest; never the newest event. `sendInputBatch` would
    /// otherwise send none of it. Pure, so the rule can be tested without a
    /// session or a clock.
    static func inputBatch(_ pending: [(seq: UInt32, blob: Data)],
                           keptSince: [UInt32: UInt64], now: UInt64)
        -> (batch: [(seq: UInt32, blob: Data)], unacked: [(seq: UInt32, blob: Data)],
            keptSince: [UInt32: UInt64], whole: Bool) {
        let owed = SMTInput.stillOwed(pending)
        // Counted by sequence, not by what is left here: with some cut or given
        // up, the newest eight left would reach back to what was passed over.
        func start(_ newest: Int) -> Int {
            pending.firstIndex { Int($0.seq) + newest > Int(pending.last?.seq ?? 0) } ?? 0
        }
        let windowStart = start(inputWindow), tailStart = start(inputTail)
        var chosen = Set(windowStart..<pending.count)
        var since: [UInt32: UInt64] = [:]
        for (index, event) in pending.enumerated() {
            let keepFor = owed.contains(index) ? owedNanos
                : index >= tailStart && SMTInput.isSaidOnce(event.blob) ? saidNanos : 0
            guard keepFor > 0 else { continue }
            // Among the newest, so carried anyway. One kept past a give-up
            // keeps its time, for when it falls behind again.
            guard index < windowStart else {
                since[event.seq] = keptSince[event.seq]
                continue
            }
            let first = keptSince[event.seq] ?? now
            if now <= first || now - first < keepFor { chosen.insert(index) }
            // An expired one still in the tail keeps its time too, or the
            // next datagram would start it again.
            since[event.seq] = first
        }
        let carried = SMTInput.withNeeds(chosen, in: pending)
        func size(_ indices: Set<Int>) -> Int {
            indices.reduce(4) { $0 + 4 + pending[$1].blob.count }
        }
        var fit = carried
        var gone: Set<Int> = []
        while size(fit) > SMT.maxPlaintext,
              let oldest = chosen.sorted().dropLast().first(where: { !owed.contains($0) }) {
            chosen.remove(oldest)
            gone.insert(oldest)
            fit = SMTInput.withNeeds(chosen, in: pending)
        }
        if size(fit) > SMT.maxPlaintext {
            fit = chosen
            while size(fit) > SMT.maxPlaintext, fit.count > 1, let oldest = fit.min() {
                fit.remove(oldest)
            }
        }
        // What did not fit and is behind the tail goes for good. Kept, a host
        // that acknowledges nothing would have the list grow for as long as
        // each press needs one before it.
        let kept = pending.indices.filter {
            fit.contains($0) || !gone.contains($0) && $0 >= tailStart
        }
        let stays = Set(kept.map { pending[$0].seq })
        // Whole, when nothing had to be cut to fit: only then is the first
        // event the lowest that may be sent again (see inputFloorFlag) -- one
        // cut is still eligible, and lies below it.
        return (fit.sorted().map { pending[$0] }, kept.map { pending[$0] },
                since.filter { stays.contains($0.key) }, fit.count == carried.count)
    }

    /// How long the last event for a key or button is kept, and repeated, once
    /// the host has stopped acknowledging: long enough to outlast a Wi-Fi roam, and as long as this
    /// side waits on a silent host before ending the session -- after which
    /// the host lets go of everything the session held anyway.
    static let owedNanos: UInt64 = 5_000_000_000
    /// How long any other key, button or text goes on being carried behind
    /// the newest events. As long as the repeat timer waits for a host that
    /// says nothing: a click that lands later than that is no longer wanted.
    static let saidNanos: UInt64 = 300_000_000

    /// What of the unacknowledged input outlives a give-up, and since when
    /// each of it has been kept.
    ///
    /// What is still owed -- see `SMTInput.stillOwed` -- and what that needs,
    /// each until `owedNanos` after it was first kept. Pure, so the rule
    /// can be tested without a session or a clock.
    static func keptPastGivingUp(_ pending: [(seq: UInt32, blob: Data)],
                                 keptSince: [UInt32: UInt64], now: UInt64)
        -> (events: [(seq: UInt32, blob: Data)], keptSince: [UInt32: UInt64]) {
        var chosen: Set<Int> = []
        var since: [UInt32: UInt64] = [:]
        for index in SMTInput.stillOwed(pending) {
            let seq = pending[index].seq
            let first = keptSince[seq] ?? now
            guard now <= first || now - first < owedNanos else { continue }
            chosen.insert(index)
            since[seq] = first
        }
        let events = SMTInput.withNeeds(chosen, in: pending).sorted().map { pending[$0] }
        return (events, since)
    }

    /// One tick of the repeat timer: what is sent again, and what of the
    /// unacknowledged input is kept.
    ///
    /// Within 300 ms of the last new event, the datagram that event went in
    /// is sent again, every tick. After that, a host that will not
    /// acknowledge is a host that is not listening, and holding the events
    /// forever would repeat them into a session that has moved on -- all but
    /// what is still owed, which is sent every tenth tick, every one of
    /// them, until the host has them or they are five seconds old. Pure, so
    /// the timer's rule can be tested without a timer.
    static func repeatStep(_ unacked: [(seq: UInt32, blob: Data)], inputAck: UInt32,
                           sinceSentMs: Double, keptSince: [UInt32: UInt64],
                           tick: Int, now: UInt64)
        -> (unacked: [(seq: UInt32, blob: Data)], keptSince: [UInt32: UInt64],
            repeats: [(seq: UInt32, blob: Data)], whole: Bool) {
        let pending = unacked.filter { $0.seq > inputAck }
        guard !pending.isEmpty else { return (unacked, keptSince, [], false) }
        guard sinceSentMs > 300 else {
            let out = inputBatch(pending, keptSince: keptSince, now: now)
            return (out.unacked, out.keptSince, out.batch, out.whole)
        }
        let kept = keptPastGivingUp(pending, keptSince: keptSince, now: now)
        guard tick % 10 == 0 else { return (kept.events, kept.keptSince, [], false) }
        let out = inputBatch(kept.events, keptSince: kept.keptSince, now: now)
        return (kept.events, kept.keptSince, out.batch, out.whole)
    }

    /// Header flag: nothing below this datagram's first sequence will be sent
    /// again. Every batch goes in sequence order, and what is older than its
    /// first event has been given up -- fallen out of the window and past the
    /// time it was still carried for -- so the host may count those as done. Without
    /// it, one loss the window never repeated was a hole its count-up
    /// acknowledgement could never step over, for the rest of the session.
    static let inputFloorFlag: UInt8 = 0x01

    /// - Parameter whole: nothing was cut to fit; see `inputFloorFlag`.
    private func sendInputBatch(_ events: [(seq: UInt32, blob: Data)], whole: Bool) {
        guard !events.isEmpty else { return }
        let packet = Self.inputPacket(events, whole: whole)
        guard packet.count <= SMT.maxPlaintext else { return }
        sendRaw(packet)
    }

    /// `events` as one datagram's plaintext, laid out as the host's input.h
    /// has it. Apart from the sending, so a test can hold it to the bytes the
    /// host's own test reads.
    static func inputPacket(_ events: [(seq: UInt32, blob: Data)], whole: Bool) -> Data {
        var packet = Data(capacity: 4 + events.reduce(0) { $0 + $1.blob.count + 4 })
        packet.append(SMT.typeInput)
        packet.append(UInt8(min(events.count, 255)))
        packet.append(whole ? inputFloorFlag : 0)
        packet.append(0)
        for event in events {
            packet.append(SMTPacket.be(UInt64(event.seq), 4))
            packet.append(event.blob)
        }
        return packet
    }

    private func sendFeedback() {
        stateLock.lock()
        let wantKeyframe = needKeyframe
        needKeyframe = false
        if wantKeyframe { stats.keyframesAsked &+= 1 }
        // From the mirror, not from the reassembler. Its counters are written
        // on the receive thread without this lock, so reading them here was a
        // race on every feedback packet -- fifty a second, for the whole
        // session. The callbacks above already copy them across under the lock.
        let complete = stats.framesComplete
        let damaged = stats.framesDamaged
        let last = lastCompleteFrame
        let received = stats.datagramsReceived
        let repaired = stats.framesRepaired
        stateLock.unlock()

        var packet = Data(capacity: 24)
        packet.append(SMT.typeFeedback)
        packet.append(wantKeyframe ? 0x01 : 0x00)
        packet.append(0)
        packet.append(0)
        packet.append(SMTPacket.be(UInt64(last), 4))
        packet.append(SMTPacket.be(complete & 0xFFFF_FFFF, 4))
        packet.append(SMTPacket.be(damaged & 0xFFFF_FFFF, 4))
        packet.append(SMTPacket.be(received & 0xFFFF_FFFF, 4))
        // Always zero before there were any, and read by no host from then.
        packet.append(SMTPacket.be(repaired & 0xFFFF_FFFF, 4))
        sendRaw(packet)
    }

    // MARK: - The timer

    private func startTimer() {
        let source = DispatchSource.makeTimerSource(queue: timerQueue)
        // 10 ms, which is the input repeat interval. Feedback and pings are
        // sent on multiples of it rather than on timers of their own.
        source.schedule(deadline: .now() + .milliseconds(10),
                        repeating: .milliseconds(10))
        var ticks = 0
        source.setEventHandler { [weak self] in
            guard let self, self.isRunning else { return }
            ticks += 1

            // Repeat the unacknowledged input tail.
            //
            // Defect #2 of the six in docs/transport-smt1.md: the redundancy
            // window repeats recent events on SUBSEQUENT datagrams, and when
            // the user stops typing there are none -- so a lost final key-up is
            // a key that stays down, and auto-repeats, until something else is
            // typed. This timer is the thing that makes that impossible.
            //
            // And gives up 300 ms after the last new event, keeping only
            // what is still owed: see `repeatStep`.
            self.stateLock.lock()
            let step = Self.repeatStep(self.unacked, inputAck: self.inputAck,
                                       sinceSentMs: Self.millis(since: self.lastInputSentAt),
                                       keptSince: self.inputKeptSince, tick: ticks,
                                       now: DispatchTime.now().uptimeNanoseconds)
            self.unacked = step.unacked
            self.inputKeptSince = step.keptSince
            self.stateLock.unlock()
            if !step.repeats.isEmpty { self.sendInputBatch(step.repeats, whole: step.whole) }

            // Still holding for a keyframe a quarter-second after asking, with
            // none of it arriving: the request or the IDR was lost. Ask again
            // -- just past the host's 200 ms rate limit, so the repeat is never
            // the one it ignores. See `KeyframeHold.reaskDue`.
            //
            // Taken in the same hold of the lock: the receive thread writes
            // `lastHeardAt` on every datagram that authenticates, roughly two
            // hundred times a second.
            self.stateLock.lock()
            if self.hold.reaskDue(now: DispatchTime.now().uptimeNanoseconds,
                                  roundTrip: self.stats.roundTrip) {
                self.needKeyframe = true
            }
            let heardAt = self.lastHeardAt
            let snapshot = self.stats
            self.stateLock.unlock()

            if ticks % 5 == 0 { self.sendFeedback() }        // 50 ms
            if ticks % 100 == 0 { self.sendPing() }          // 1 s

            let silentMs = Self.millis(since: heardAt)
            if silentMs > 5000 {
                let reason = Self.silenceReason(datagramsReceived: snapshot.datagramsReceived)
                Log.error(reason == .neverHeard
                    ? "[media] nothing from the host on UDP port \(self.port) in 5 s"
                    : "[media] the host has been silent for 5 s")
                self.endedByItself(reason)
            }
            if ticks % 5 == 0 { self.onStats?(snapshot) }
        }
        source.resume()
        timer = source
    }

    // MARK: - Receiving

    private func nowMicros() -> UInt64 {
        (DispatchTime.now().uptimeNanoseconds &- startedAt) / 1000
    }

    /// Milliseconds since a timestamp another thread may have just moved.
    ///
    /// UInt64 subtraction TRAPS on underflow in Swift, and `now` and the stored
    /// stamp are read at different instants: the compiler is free to put the
    /// load of the field after the call that produced `now`, so the receive
    /// thread can write a NEWER value in between. The result is a process that
    /// dies with "arithmetic overflow" a few seconds into a stream, on a line
    /// whose arithmetic is obviously non-negative. It was.
    private static func millis(since stamp: UInt64) -> Double {
        let now = DispatchTime.now().uptimeNanoseconds
        return now > stamp ? Double(now - stamp) / 1e6 : 0
    }

    private func receiveLoop() {
        // Signalled however this returns, including the early exits below:
        // `stop()` waits on it before closing the socket, and a path that
        // forgot to signal would stall it for a second and then strand the
        // descriptor on a closer thread that never gets to close it.
        defer { receiveFinished.signal() }
        var buffer = [UInt8](repeating: 0, count: 2048)
        // The descriptor is read once, here. `stop()` does not close it until
        // this function has returned, so a local copy is valid for the whole
        // loop and is not a field two threads share.
        let socket = fd
        while isRunning {
            // A picture with something missing is asked about by the clock, and
            // the receive timeout is far too long for that. Waited for here
            // instead, and only while there is one.
            if reassembler.needsClock, Self.nothingQueued(on: socket, within: Self.repairTickMs) {
                reassembler.tick()
                lastTickAt = DispatchTime.now().uptimeNanoseconds
                continue
            }
            let n = recv(socket, &buffer, buffer.count, 0)
            if n <= 0 {
                // A timeout, which is the only quiet moment there is: retire
                // assemblies that will never complete.
                reassembler.tick()
                lastTickAt = DispatchTime.now().uptimeNanoseconds
                continue
            }
            // AND WHILE PACKETS ARE ARRIVING, which is when it matters. The
            // idle path above only runs after 200 ms of complete silence, and a
            // stream that is losing fragments is not silent -- so a picture
            // missing one fragment was never retired, never reported damaged,
            // and never prompted the keyframe that would have recovered it.
            // Its 512 KB assembly buffer stayed in `building` for the life of
            // the session, one per lost fragment, and the picture the user was
            // looking at simply stopped moving.
            //
            // Only with nothing else waiting in the socket, though. The idle
            // clock runs from when a fragment was handled, not when it arrived,
            // so after this thread stalled -- a decoder rebuilt, a slow log
            // write -- every picture looked idle while its remaining fragments
            // sat queued behind the stall, was given up, and cost a keyframe.
            let datagram = Data(buffer[0..<n])
            let opened = SMTPacket.open(datagram, direction: fromHost, window: &window,
                                        sessionTag: sessionTag)
            // Counted once it is the host's: forged ones, which anyone who can
            // spoof its address may send, inflated the bitrate the window
            // shows and the count the feedback reports.
            if opened != nil {
                stateLock.lock()
                stats.datagramsReceived &+= 1
                stats.bytesReceived &+= UInt64(n)
                lastHeardAt = DispatchTime.now().uptimeNanoseconds
                stateLock.unlock()
            }
            if let (plaintext, counter) = opened { handle(plaintext, counter: counter) }
            // After the datagram in hand is handled, so that "nothing queued"
            // means everything that arrived has been seen. And at least every
            // 100 ms whatever the socket holds, so a receive thread that never
            // empties its queue still retires what will not complete.
            let sinceTick = Self.millis(since: lastTickAt)
            let period = reassembler.needsClock ? Double(Self.repairTickMs) : 25
            if sinceTick >= period {
                let quiet = Self.nothingQueued(on: socket)
                if quiet || sinceTick >= 100 {
                    reassembler.tick(quiet: quiet)
                    lastTickAt = DispatchTime.now().uptimeNanoseconds
                }
            }

        }
    }

    /// How often a picture being repaired is looked at, in milliseconds.
    private static let repairTickMs: Int32 = 5

    /// Whether the socket has no datagram waiting to be read, nor gets one
    /// `within` so many milliseconds.
    private static func nothingQueued(on socket: Int32, within milliseconds: Int32 = 0) -> Bool {
        var ready = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
        return poll(&ready, 1, milliseconds) <= 0
    }

    private func handle(_ plaintext: Data, counter: UInt64) {
        guard let type = plaintext.first else { return }
        switch type {
        case SMT.typeVideo:
            reassembler.ingest(plaintext, counter: counter)
        case SMT.typeAudio:
            guard let packet = SMTAudioPacket(plaintext: plaintext) else { return }
            stateLock.lock()
            stats.audioPackets &+= 1
            stateLock.unlock()
            onAudio?(packet)
        case SMT.typePong:
            guard plaintext.count >= 9 else { return }
            let sent = SMTPacket.readBE([UInt8](plaintext)[1..<9])
            let now = nowMicros()
            // The echoed stamp is this Mac's own clock, so an honest pong is
            // never from the future -- but `&-` is there because a host that
            // echoes the wrong eight bytes would otherwise trap, and what it
            // wraps to is around 1.8e13 milliseconds. The smoothing below has no
            // way back from that: one bad sample sets the reported round trip to
            // half a billion years and every later sample moves it 20% of the way
            // towards the truth, so the figure stays useless for the whole
            // session. Discarded rather than smoothed.
            guard now >= sent else { return }
            let rtt = Double(now - sent) / 1000.0
            guard rtt < 10_000 else {
                Log.debug("[media] ignoring a pong claiming a \(Int(rtt)) ms round trip")
                return
            }
            stateLock.lock()
            // A little smoothing, because one sample of a round trip on a
            // shared link says more about that instant than about the path.
            stats.rttMs = stats.rttMs == 0 ? rtt : stats.rttMs * 0.8 + rtt * 0.2
            let smoothed = stats.rttMs
            stateLock.unlock()
            reassembler.roundTripMs = smoothed
        case SMT.typeHostStat:
            guard let stat = SMTHostStat(plaintext: plaintext) else { return }
            stateLock.lock()
            inputAck = stat.inputAck
            unacked.removeAll { $0.seq <= stat.inputAck }
            stateLock.unlock()
            if stat.conditions != hostConditions {
                hostConditions = stat.conditions
                onHostConditions?(stat.conditions)
            }
            if SMTHostStat.hasLetGo(stat.lettingsGo, since: lettingsGo) {
                lettingsGo = stat.lettingsGo
                onHostLetGo?()
            }
        case SMT.typeBye:
            Log.info("[media] the host ended the session")
            endedByItself(.hostEnded)
        default:
            break
        }
    }
}
