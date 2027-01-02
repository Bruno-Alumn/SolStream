import Foundation
import VideoToolbox
import CoreVideo
import CoreMedia
import QuartzCore
import MediaSession
import SolStreamLogging

/// Decodes H.264 or HEVC frames with VideoToolbox's hardware decoder.
///
/// Frames arrive from the reassembler in Annex-B form (start-code delimited).
/// VideoToolbox does not accept Annex-B: a `CMSampleBuffer` must hold AVCC —
/// each NAL unit prefixed with its big-endian length, matching the
/// `nalUnitHeaderLength` the format description was created with. Feeding it
/// raw Annex-B makes the decoder read `00 00 00 01` as a 1-byte NAL and produce
/// nothing, so the conversion below is what actually gets pictures on screen.
///
/// The parameter sets come in-band: the host prefixes them to every IDR that
/// the encoder did not inline them into — see `Encoder::Emit` — so the format
/// description is built from the stream itself and there is nothing to parse
/// out of band. SPS and PPS for H.264; VPS, SPS and PPS for HEVC, whose NAL
/// headers are two bytes and whose keyframes are any IRAP picture rather than
/// an IDR alone. See `VideoNAL`.
public final class VideoDecoder {
    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private let frameCallback: (CVPixelBuffer) -> Void

    /// What the host said it is sending. Fixed for the decoder's life: a
    /// session's codec is agreed once, in `media open`.
    public let codec: VideoCodec

    /// The latest of each parameter set, by NAL type: 7 and 8 for H.264, 32,
    /// 33 and 34 for HEVC.
    private var parameterSets: [Int: Data] = [:]
    private var lastKeyframeRequest = Date.distantPast
    private var loggedFirstFrame = false
    /// Last decode error and when it was logged, so a decoder failing on every
    /// frame at 60fps cannot spend the whole log file on one repeated line.
    private var lastDecodeError: OSStatus = noErr
    private var lastDecodeErrorLog = Date.distantPast

    /// How often to re-ask the host for an IDR while we have no parameter sets.
    private static let keyframeRequestInterval: TimeInterval = 0.5

    /// Guards the session against teardown while a decode is in flight.
    /// `decode()` runs on the media queue; `shutdown()` is called from the main
    /// thread, and the VideoToolbox callback holds an unretained pointer to
    /// self, so releasing the session underneath an in-flight frame would be a
    /// use-after-free.
    private let lock = NSLock()
    private var isShutDown = false

    /// A failure the decompression output callback saw, waiting to be dealt
    /// with by the next `decode()`. Guarded by `failureLock` — which exists
    /// precisely so that the callback never touches `lock`; see
    /// `noteAsyncDecodeFailure`.
    private let failureLock = NSLock()
    private var pendingAsyncFailure: OSStatus = noErr
    /// A picture came out of the session since the last `decode()` looked.
    /// Guarded by `failureLock`, for the same reason.
    private var decodedSinceLastLook = false

    /// Whether a failure has cost the session its reference pictures, so that
    /// nothing but an IDR can be decoded. Guarded by `lock`.
    private var recovery = SessionRecovery()

    /// Called when the decoder needs a keyframe: no parameter sets yet, or a
    /// failure that cost it the pictures the next ones refer to. Pictures that
    /// are not IDRs are of no use to it until one arrives.
    public var onKeyframeNeeded: (() -> Void)?

    public typealias FrameCallback = (CVPixelBuffer) -> Void

    public init(codec: VideoCodec = .h264, frameCallback: @escaping FrameCallback) {
        self.codec = codec
        self.frameCallback = frameCallback
    }

    /// Whether this Mac decodes `codec` in hardware. Every Apple silicon Mac
    /// does HEVC; an Intel one may not, and decoding it in software at 60 fps
    /// is not something to choose for anyone by default.
    public static func decodesInHardware(_ codec: VideoCodec) -> Bool {
        VTIsHardwareDecodeSupported(codec == .hevc ? kCMVideoCodecType_HEVC
                                                   : kCMVideoCodecType_H264)
    }

    /// The parameter-set NAL types a format description is built from, in the
    /// order VideoToolbox wants them.
    private var parameterSetTypes: [Int] {
        codec == .hevc ? [32, 33, 34] : [7, 8]
    }

    deinit {
        shutdown()
    }

    /// Drain in-flight frames and tear the session down. Safe to call twice.
    /// Must complete before the decoder is released.
    public func shutdown() {
        lock.lock()
        defer { lock.unlock() }
        guard !isShutDown else { return }
        isShutDown = true
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
    }

    /// Decode one complete Annex-B frame.
    public func decode(_ annexB: Data, isIDR: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard !isShutDown else { return }

        let nalUnits = Self.splitAnnexB(annexB)
        guard !nalUnits.isEmpty else { return }

        var pictureNALs: [Range<Int>] = []
        var parameterSetsChanged = false
        // The host's flag, or an IDR slice in the picture itself.
        var startsOver = isIDR

        for nal in nalUnits where nal.count >= VideoNAL.headerLength(codec) {
            let type = VideoNAL.type(codec, first: annexB[nal.lowerBound])
            switch VideoNAL.role(codec, type: type) {
            case .parameterSet:
                let unit = annexB[nal]
                if parameterSets[type] != unit {
                    parameterSets[type] = Data(unit)
                    parameterSetsChanged = true
                }
            case .other:  // SEI, delimiters, filler — not needed
                continue
            case .keyframeSlice:  // IDR, or for HEVC any IRAP picture
                startsOver = true
                pictureNALs.append(nal)
            case .slice:
                pictureNALs.append(nal)
            }
        }

        // Anything the output callback failed on since the last frame. It is
        // handled here, on the thread that owns the session, rather than there:
        // see `noteAsyncDecodeFailure`. The session may be dropped by this, in
        // which case the `session == nil` test further down rebuilds it from
        // this frame's parameter sets -- if this frame is an IDR, which is then
        // the repair rather than a reason to ask for another one.
        let (asyncFailure, decoded) = takeAsyncState()
        if decoded {
            recovery.pictureDecoded()
        }
        if asyncFailure != noErr {
            noteDecodeFailure(asyncFailure, beforeIdr: startsOver)
        }

        // A session dropped by a failure is rebuilt by an IDR and nothing
        // else. See `SessionRecovery`.
        guard recovery.admit(isIdr: startsOver) else {
            requestKeyframe(after: max(Self.keyframeRequestInterval,
                                       recovery.keyframeWait(Self.keyframeRequestInterval)))
            return
        }

        // Rebuild when the parameter sets change, and also when the session
        // was lost: VideoToolbox can invalidate a session (GPU reset, display
        // change) and the host will keep sending the *same* SPS/PPS, so waiting
        // for a parameter-set change would blackscreen the stream for good.
        let sets = parameterSetTypes.compactMap { parameterSets[$0] }
        //
        // After a build has failed, only an IDR tries again: a P-frame cannot
        // start a stream, and trying with each one counted every frame as a
        // failure -- the back-off below measures IDRs asked for and tried.
        if sets.count == parameterSetTypes.count, parameterSetsChanged || session == nil,
           buildFailures == 0 || startsOver {
            rebuildSession(parameterSets: sets)
        }

        guard let formatDescription, let session else {
            // An IDR that never reached a session failed to build, not to
            // decode: that has its own back-off just below.
            if startsOver { recovery.keyframeNotTried() }
            // The parameter sets came and the decoder still could not be built
            // from them: asking for another IDR every half second would only
            // make the host send megabits of them, forever. Asked again less
            // and less often instead, up to every ten seconds -- a decoder that
            // failed after a wake or a GPU switch may build at the next one.
            if buildFailures > 0 {
                let wait = min(Self.keyframeRequestInterval * pow(2, Double(buildFailures - 1)), 10)
                if Date().timeIntervalSince(lastKeyframeRequest) >= wait,
                   requestKeyframeNow(throttled: false) {
                    Log.error("[decode] the \(codec.title) decoder could not be built "
                              + "(\(buildFailures) tries); asking for another IDR")
                }
                return
            }
            // Nothing to decode against yet — ask the host for an IDR so the
            // parameter sets show up, and keep asking: the request is one
            // datagram, and it can be lost.
            if requestKeyframeNow(throttled: true) {
                Log.info("[decode] no parameter sets yet — requesting an IDR frame")
            }
            return
        }

        guard !pictureNALs.isEmpty else { return }

        let avccBytes = pictureNALs.reduce(0) { $0 + 4 + $1.count }
        guard let sampleBuffer = Self.makeSampleBuffer(annexB, nals: pictureNALs,
                                                       length: avccBytes,
                                                       formatDescription: formatDescription) else {
            return
        }

        var flagsOut: VTDecodeInfoFlags = []
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            // No _EnableTemporalProcessing: it lets VideoToolbox hold pictures
            // back to reorder them, which a stream with no B-frames never needs
            // and which only adds latency.
            flags: [._EnableAsynchronousDecompression],
            frameRefcon: nil,
            infoFlagsOut: &flagsOut
        )

        if status != noErr {
            noteDecodeFailure(status)
        } else if !loggedFirstFrame {
            loggedFirstFrame = true
            Log.info("[decode] first frame submitted (\(avccBytes) bytes, IDR: \(isIDR))")
        }
    }

    // MARK: - Annex-B

    /// Split an Annex-B byte stream into NAL units, dropping the start codes.
    /// The ranges are indices into `data` itself, so nothing is copied.
    static func splitAnnexB(_ data: Data) -> [Range<Int>] {
        VideoNAL.splitAnnexB(data)
    }

    // MARK: - Format description

    /// A format description from parameter sets in the order
    /// `parameterSetTypes` lists them, with four-byte NAL lengths.
    static func makeFormatDescription(codec: VideoCodec, parameterSets: [Data])
        -> (CMVideoFormatDescription?, OSStatus) {
        let bytes = parameterSets.map { [UInt8]($0) }
        var sizes = bytes.map(\.count)
        var newFormat: CMVideoFormatDescription?
        // Each array's storage pinned for the length of the call, however many
        // there are: two for H.264, three for HEVC.
        func withPointers(_ index: Int, _ pointers: [UnsafePointer<UInt8>],
                          _ body: ([UnsafePointer<UInt8>]) -> OSStatus) -> OSStatus {
            guard index < bytes.count else { return body(pointers) }
            return bytes[index].withUnsafeBufferPointer { buffer in
                withPointers(index + 1, pointers + [buffer.baseAddress!], body)
            }
        }
        let status = withPointers(0, []) { pointers in
            var pointers = pointers
            return pointers.withUnsafeMutableBufferPointer { pointerBuffer in
                sizes.withUnsafeMutableBufferPointer { sizeBuffer in
                    switch codec {
                    case .h264:
                        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: bytes.count,
                            parameterSetPointers: pointerBuffer.baseAddress!,
                            parameterSetSizes: sizeBuffer.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &newFormat)
                    case .hevc:
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: bytes.count,
                            parameterSetPointers: pointerBuffer.baseAddress!,
                            parameterSetSizes: sizeBuffer.baseAddress!,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &newFormat)
                    }
                }
            }
        }
        return (newFormat, status)
    }

    /// Put a failure the output callback saw where the next `decode()` will
    /// find it, and do nothing else there.
    ///
    /// The callback used to take `lock` and call `noteDecodeFailure` directly,
    /// and that could hang the thread that submitted the frame against itself.
    /// `_EnableAsynchronousDecompression` is permission, not a promise:
    /// VideoToolbox is free to run the output callback on the caller's own
    /// thread from inside `VTDecompressionSessionDecodeFrame`, and
    /// `VTDecompressionSessionWaitForAsynchronousFrames` drains outstanding
    /// callbacks on the calling thread by design. Both of those are called with
    /// `lock` held, and `lock` is an `NSLock` — not recursive — so the callback
    /// would wait for a lock its own thread already owned. On the decode path
    /// that is the media queue stopping dead; on the shutdown path it is the
    /// main thread, and the app never quits.
    ///
    /// Recording the status and leaving is enough. `decode()` picks it up on
    /// the next frame — 16 ms later at 60fps — and does the logging and the
    /// session rebuild on the thread that owns the session, which is where
    /// invalidating a session VideoToolbox is currently standing inside of
    /// belongs anyway.
    func noteAsyncDecodeFailure(_ status: OSStatus) {
        failureLock.lock()
        pendingAsyncFailure = status
        failureLock.unlock()
    }

    /// A picture came out of the session; `decode()` tells `recovery`, which
    /// is guarded by `lock` and so out of the callback's reach. Any earlier
    /// async failure has already been overtaken by this decoded picture and
    /// must not tear down the recovered session on the next `decode()`.
    func noteAsyncPicture() {
        failureLock.lock()
        decodedSinceLastLook = true
        pendingAsyncFailure = noErr
        failureLock.unlock()
    }

    /// Read and clear the pending async callback state.
    func takeAsyncState() -> (failure: OSStatus, decoded: Bool) {
        failureLock.lock()
        let failure = pendingAsyncFailure
        pendingAsyncFailure = noErr
        let decoded = decodedSinceLastLook
        decodedSinceLastLook = false
        failureLock.unlock()
        return (failure, decoded)
    }

    /// Whether a dropped session is currently waiting for an IDR; for tests.
    var isAwaitingIdr: Bool {
        lock.lock()
        defer { lock.unlock() }
        return recovery.awaitingIdr
    }

    /// Deal with a decode failure, rebuilding the session for the errors Apple
    /// documents as recoverable only that way.
    ///
    /// Only `kVTInvalidSessionErr` used to drop the session. Everything else was
    /// logged and the frame discarded — including `kVTVideoDecoderMalfunctionErr`
    /// and `kVTVideoDecoderBadDataErr`, where recreating the session *is* the
    /// documented recovery. That mattered more than it sounds: the host repeats
    /// the same SPS/PPS ahead of every IDR, so `parameterSetsChanged` stays
    /// false, and the one other thing that rebuilds a session never fired. A
    /// decoder that malfunctioned once stayed wedged for the rest of the
    /// connection, showing a frozen picture that no keyframe could repair.
    ///
    /// `beforeIdr` says the failure was an earlier frame's, found waiting just
    /// as an IDR is about to be decoded.
    ///
    /// Call with `lock` held.
    func noteDecodeFailure(_ status: OSStatus, beforeIdr: Bool = false) {
        // A wedged decoder fails on every frame, 60 times a second. Unthrottled
        // that is the log file's whole budget spent on one repeated line.
        let now = Date()
        if status != lastDecodeError || now.timeIntervalSince(lastDecodeErrorLog) > 5 {
            Log.error("[decode] VTDecompressionSessionDecodeFrame failed: \(status)")
            lastDecodeError = status
            lastDecodeErrorLog = now
        }

        guard recovery.costsSession(status) else {
            // Not one that costs the session, but the frame is still lost --
            // and with it the picture the next ones are built on. Without a
            // new IDR they decode against something that never existed, and
            // the picture smears until the host happens to send one. Asked
            // for, waiting longer each time it goes on failing.
            // Not when the frame in hand is an IDR: that repairs it already.
            if status != noErr, !beforeIdr {
                let wait = recovery.frameLost(Self.keyframeRequestInterval)
                if wait == 0 || Date().timeIntervalSince(lastKeyframeRequest) >= wait {
                    Log.info("[decode] a frame was lost (\(status)); asking for an IDR"
                             + (recovery.framesLost > 1 ? " (\(recovery.framesLost) in a row)" : ""))
                    requestKeyframeNow(throttled: false)
                }
            }
            return
        }
        invalidateSession()
        // The next IDR rebuilds it; ask for one now rather than waiting for
        // the host's own keyframe interval. Unless that IDR is the frame in
        // hand, in which case it is already here -- or the IDRs before it
        // failed too: a Mac that cannot decode this stream at all asked for
        // one after every failure, and the host sent five a second for as long
        // as the window stayed open. Those wait longer each time instead.
        if recovery.sessionDropped(beforeIdr: beforeIdr) {
            requestKeyframe(after: recovery.keyframeWait(Self.keyframeRequestInterval))
        }
    }

    /// Ask the host for an IDR unless one was asked for less than `wait` ago.
    /// Call with `lock` held.
    private func requestKeyframe(after wait: TimeInterval) {
        if wait > 0, Date().timeIntervalSince(lastKeyframeRequest) < wait {
            return
        }
        if requestKeyframeNow(throttled: false), wait > Self.keyframeRequestInterval {
            Log.error("[decode] the \(codec.title) decoder failed on "
                      + "\(recovery.failedKeyframes) IDRs in a row; asking for another")
        }
    }

    /// Builds in a row that failed with parameter sets in hand; see `decode`.
    private var buildFailures = 0

    /// Ask the host for an IDR, at most every `keyframeRequestInterval` when
    /// `throttled`. Returns whether it asked. Call with `lock` held.
    @discardableResult
    private func requestKeyframeNow(throttled: Bool) -> Bool {
        let now = Date()
        if throttled,
           now.timeIntervalSince(lastKeyframeRequest) < Self.keyframeRequestInterval {
            return false
        }
        lastKeyframeRequest = now
        onKeyframeNeeded?()
        return true
    }

    // MARK: - Session

    private func rebuildSession(parameterSets: [Data]) {
        invalidateSession()

        let (made, status) = Self.makeFormatDescription(codec: codec,
                                                        parameterSets: parameterSets)
        guard status == noErr, let newFormat = made else {
            Log.error("[decode] could not build a format description: \(status)")
            buildFailures += 1
            return
        }
        formatDescription = newFormat

        let dimensions = CMVideoFormatDescriptionGetDimensions(newFormat)
        Log.info("[decode] stream is \(codec.title) \(dimensions.width)x\(dimensions.height)")

        let attributes: [CFString: Any] = [
            // As the decoder has it, luma and colour apart: `PictureRenderer`
            // makes RGB of it as it draws. Asked for BGRA, VideoToolbox makes
            // that after decoding, in a picture of its own.
            kCVPixelBufferPixelFormatTypeKey: [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                               kCVPixelFormatType_420YpCbCr8BiPlanarFullRange],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]

        let outputCallback: VTDecompressionOutputCallback = { refcon, _, status, _, imageBuffer, _, _ in
            guard let refcon else { return }
            let decoder = Unmanaged<VideoDecoder>.fromOpaque(refcon).takeUnretainedValue()
            guard status == noErr, let pixelBuffer = imageBuffer else {
                // Asynchronous failures were logged and nothing more, so a
                // session that malfunctioned only on this path stayed wedged.
                if status != noErr {
                    decoder.noteAsyncDecodeFailure(status)
                }
                return
            }
            decoder.noteAsyncPicture()
            decoder.frameCallback(pixelBuffer)
        }

        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: outputCallback,
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )

        var newSession: VTDecompressionSession?
        let sessionStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: newFormat,
            decoderSpecification: [
                kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true
            ] as CFDictionary,
            imageBufferAttributes: attributes as CFDictionary,
            outputCallback: &callbackRecord,
            decompressionSessionOut: &newSession
        )

        guard sessionStatus == noErr, let newSession else {
            Log.error("[decode] VTDecompressionSessionCreate failed: \(sessionStatus)")
            buildFailures += 1
            return
        }
        session = newSession
        buildFailures = 0
        Log.info("[decode] \(codec.title) decoder ready"
                 + (Self.decodesInHardware(codec) ? "" : " (in software: this Mac has no hardware decoder for it)"))
    }

    /// Drain the session before letting it go. Its frames still in flight
    /// would otherwise report afterwards, and their failures -- the callback
    /// cannot tell one session from the next -- were found by the next frame
    /// and dropped the healthy session that replaced it: a freeze and a second
    /// IDR asked for nothing, at every resolution change. Draining runs those
    /// callbacks now, and what they failed on belonged to the old session, so
    /// it is forgotten with it, and so are its pictures. Safe with `lock` held: the callback never
    /// takes it.
    private func invalidateSession() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
            failureLock.lock()
            pendingAsyncFailure = noErr
            decodedSinceLastLook = false
            failureLock.unlock()
        }
        session = nil
    }

    /// A sample buffer holding `nals` of `annexB` in AVCC form: each NAL unit
    /// after its four-byte big-endian length, written straight into a block
    /// of `length` bytes allocated once.
    private static func makeSampleBuffer(_ annexB: Data, nals: [Range<Int>], length: Int,
                                         formatDescription: CMVideoFormatDescription) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else {
            Log.error("[decode] CMBlockBufferCreateWithMemoryBlock failed: \(status)")
            return nil
        }

        var destination: UnsafeMutablePointer<CChar>?
        status = CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil,
                                             totalLengthOut: nil, dataPointerOut: &destination)
        guard status == kCMBlockBufferNoErr, let destination else {
            Log.error("[decode] CMBlockBufferGetDataPointer failed: \(status)")
            return nil
        }
        annexB.withUnsafeBytes { source in
            var out = UnsafeMutableRawPointer(destination)
            for nal in nals {
                withUnsafeBytes(of: UInt32(nal.count).bigEndian) { prefix in
                    out.copyMemory(from: prefix.baseAddress!, byteCount: 4)
                }
                out = out.advanced(by: 4)

                out.copyMemory(from: source.baseAddress!.advanced(by: nal.lowerBound - annexB.startIndex),
                               byteCount: nal.count)
                out = out.advanced(by: nal.count)
            }
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 90000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = length

        var sampleBuffer: CMSampleBuffer?

        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr else {
            Log.error("[decode] CMSampleBufferCreateReady failed: \(status)")
            return nil
        }
        return sampleBuffer
    }
}

/// What `decode()` does after a failure that cost it its session, kept apart
/// from VideoToolbox so it can be tested with statuses and keyframe flags.
///
/// A session rebuilt after a failure has no reference pictures, so every
/// P-frame decoded into it fails -- asynchronously, with
/// kVTVideoDecoderBadDataErr. Each of those failures used to drop the session
/// and the next P-frame to build another: a VTDecompressionSessionCreate and an
/// invalidate, 8-11 ms together, on the media thread for every frame until the
/// IDR arrived. And when it did, the last P-frame's failure was found waiting,
/// dropped the session once more and asked for a second IDR that the host then
/// sent for nothing.
struct SessionRecovery {
    /// A failure dropped the session, and only an IDR can start the next one.
    private(set) var awaitingIdr = false

    /// The statuses that say the session itself is no use any more: those
    /// Apple documents as recoverable only by a new one, and a decoder or
    /// session that has gone.
    static func dropsSession(_ status: OSStatus) -> Bool {
        status == kVTInvalidSessionErr
            || status == kVTVideoDecoderMalfunctionErr
            || status == kVTVideoDecoderBadDataErr
            || status == kVTVideoDecoderRemovedErr
            || status == kVTSessionMalfunctionErr
    }

    /// Whether a failure costs the session: by what it says, or because two
    /// IDRs have gone into it since it last gave a picture. Whatever is wrong,
    /// the next one is better off in a new session than in that one. Two, as
    /// the failure may be of a frame from before the first.
    func costsSession(_ status: OSStatus) -> Bool {
        Self.dropsSession(status) || (status != noErr && failedKeyframes >= 2)
    }

    /// IDRs let through since a picture last came out of the session. One
    /// that is followed by a failure is an IDR this Mac could not decode.
    private(set) var failedKeyframes = 0

    /// The session has been dropped. Returns whether to ask the host for an
    /// IDR: not when the failure was an earlier frame's found just as an IDR
    /// is about to be decoded, because that IDR starts the new session itself.
    mutating func sessionDropped(beforeIdr: Bool) -> Bool {
        if beforeIdr { return false }
        awaitingIdr = true
        return true
    }

    /// Whether a picture may go to the session. An IDR always may, and ends
    /// the wait; anything else waits with it.
    mutating func admit(isIdr: Bool) -> Bool {
        if isIdr {
            awaitingIdr = false
            failedKeyframes += 1
            return true
        }
        return !awaitingIdr
    }

    /// An IDR let through never reached a session, because none could be
    /// built: not one this Mac failed to decode.
    mutating func keyframeNotTried() {
        failedKeyframes = max(0, failedKeyframes - 1)
    }

    /// A picture came out: whatever failed before, this stream decodes.
    mutating func pictureDecoded() {
        failedKeyframes = 0
        framesLost = 0
    }

    /// Frames lost in a row to failures that keep the session; see
    /// `frameLost`.
    private(set) var framesLost = 0

    /// A frame was lost to a failure that keeps the session. How long since
    /// the last IDR asked for before asking again: at once for the first, then
    /// twice as long each time, to 10 seconds -- a failure on every frame must
    /// not ask the host for a keyframe on every frame.
    mutating func frameLost(_ interval: TimeInterval) -> TimeInterval {
        framesLost += 1
        guard framesLost > 1 else { return 0 }
        return min(interval * pow(2, Double(framesLost - 2)), 10)
    }

    /// How long to leave it before asking for another IDR after a failure.
    /// None after the first: one bad IDR is a glitch. After that the stream is
    /// one this Mac cannot decode -- too large for its hardware, a profile it
    /// lacks -- and every IDR asked for is megabits the host sends for
    /// nothing, so the wait doubles from `interval`, up to ten seconds, in
    /// case it decodes after a wake or a GPU switch.
    func keyframeWait(_ interval: TimeInterval) -> TimeInterval {
        guard failedKeyframes > 1 else { return 0 }
        return min(interval * pow(2, Double(failedKeyframes - 2)), 10)
    }
}
