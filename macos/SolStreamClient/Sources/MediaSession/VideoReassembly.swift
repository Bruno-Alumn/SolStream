// VideoReassembly.swift — turn fragments back into coded pictures.
//
// The video header is sixteen bytes, and `fragOff` is a BYTE OFFSET rather than
// a fragment index. That makes a fragment a memcpy at base+off, and it means
// variable-length fragments -- which is what slice-early sending produces --
// need no index arithmetic at all.
//
//   off  w  field
//    0   1  type = 0x10
//    1   1  flags: 0x01 frame start, 0x04 frame end, 0x08 IDR, 0x10 sent again
//    2   1  ltr
//    3   1  sliceId
//    4   4  frameId
//    8   3  fragOff
//   11   1  parameter-set generation
//   12   4  captureUs, the host's clock when the picture was captured
//
// WITH A HOST THAT SENDS LOST BYTES AGAIN (`repairs`), a picture with a gap in
// it is asked about and waited for, a little, and the ones after it wait behind
// it: they refer to it, and reach the decoder in order or not at all. When
// nothing is missing nothing waits. With an older host none of that is so, and
// a picture still open when a later one finishes is given up on the spot.
//
// Only from a keyframe on. Until one starts to arrive, and after a picture has
// been given up for lost until the next one does, nothing that comes can be
// decoded, so nothing is asked for and the older rules hold.

import Foundation

public final class VideoReassembler {

    public struct Picture {
        public let frameId: UInt32
        public let bytes: Data
        public let isIdr: Bool
    }

    /// What the pictures are coded in, which decides how a keyframe is
    /// recognised in one the host did not flag. Set before the first packet.
    public let codec: VideoCodec

    public var onPicture: ((Picture) -> Void)?
    /// A picture that will never be complete. The caller decides whether that is
    /// worth a keyframe request.
    public var onDamaged: ((UInt32) -> Void)?
    /// A fragment of an IDR has arrived, for a picture not yet finished: the
    /// keyframe the caller may be waiting for is on its way.
    public var onIdrFragment: ((UInt32) -> Void)?
    /// Bytes to ask the host for again, now, oldest picture first. Only with
    /// `repairs`.
    public var onMissing: (([VideoRange]) -> Void)?

    /// The host said it sends lost bytes again when asked.
    public let repairs: Bool
    /// The round trip to the host, which every wait for a repair is worked out
    /// from, or nil while none has been measured.
    public var roundTripMs: Double?
    /// The clock, in uptime nanoseconds; a test has its own.
    var clock: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }

    public private(set) var complete: UInt64 = 0
    public private(set) var damaged: UInt64 = 0
    /// Pictures the host was asked to send some of again, and those of them
    /// that were made whole by it. The rest came late by themselves, were made
    /// needless by a keyframe, or are in `damaged`.
    public private(set) var asked: UInt64 = 0
    public private(set) var repaired: UInt64 = 0

    /// Close a picture this long after its LAST fragment, not its first.
    ///
    /// Timing from the first fragment is defect #5 of the six in
    /// docs/transport-smt1.md: an IDR on a 20 Mbit/s path takes 80-160 ms to
    /// arrive, so a 25 ms timer started at its first fragment declares it
    /// damaged before it has landed and asks for another one -- which is bigger.
    /// An idle timeout is the standard reassembly rule and does not have that
    /// failure.
    ///
    /// Not for a picture that can be repaired: 25 ms is less than one round
    /// trip on many links, so that has limits of its own, worked out from the
    /// round trip. See VideoRepair.
    private let idleTimeoutMs: Double = 25

    /// The largest picture this will assemble. Above it a picture is refused
    /// and reported damaged, rather than assembled from whatever fitted.
    ///
    /// The buffer used to be a fixed 512 KB and any picture past it was thrown
    /// away for good, which was reachable rather than theoretical: `--bitrate`
    /// on this side has no upper bound and the host enforces only a lower one,
    /// so a large enough setting turns every IDR into a picture this side
    /// refuses -- and the stream never recovers, because the keyframe it then
    /// asks for is bigger still. The buffer now grows to whatever a picture
    /// actually claims.
    ///
    /// 16 MiB is not a taste judgement. `fragOff` is 24 bits wide, so it can
    /// only address the first 16 MiB of a picture; the host writes that offset
    /// with a three-byte `PutBE`, so a picture past this has already had its
    /// later offsets wrapped round to the front and could not be reassembled by
    /// anybody. Refusing it is the honest answer, and it is reported damaged so
    /// the caller asks for a keyframe rather than waiting on a picture that
    /// will never arrive.
    private static let maxPictureBytes = 1 << 24
    /// Pictures assembled at once, and the bytes they may hold between them.
    /// A real stream has two or three in flight; a host sending fragments of
    /// hundreds, each reaching for the 16 MiB end of the offset, held them all
    /// until the idle timeout -- gigabytes, from a host gone bad. Past either,
    /// the oldest are given up, as damaged, before a new one starts.
    static let maxAssemblies = 32
    static let maxBufferedBytes = 96 << 20
    /// Whole pictures waiting behind one being repaired: the fifth of a second
    /// that lasts at 240 a second, and more.
    static let maxWaiting = 64

    private struct Assembly {
        var bytes: [UInt8]
        /// The byte ranges actually written, merged and in ascending order.
        ///
        /// This used to be a running total of received payload lengths, which
        /// made completion mean "as many bytes have arrived as the picture is
        /// long" instead of "every byte of the picture is here". The two are
        /// not the same as soon as a fragment arrives twice or two fragments
        /// overlap: the count reaches the picture's length while a hole is
        /// still open, and the picture goes to the decoder with a run of zeroes
        /// in the middle of it. That is worse than a picture reported damaged,
        /// because nothing reports it -- the decoder is handed a broken slice
        /// and the image tears or stalls with no keyframe request behind it.
        var covered: [(start: Int, end: Int)] = []
        var total = -1
        var isIdr = false
        var lastSeen: UInt64
        /// What is known to be missing of it, kept only with `repairs`.
        var gaps = VideoGaps()
        /// The host was asked to send some of it again, and some of what it
        /// is made of came for that.
        var wasAsked = false
        var isMended = false

        /// Record `[start, end)` as present, absorbing any range it touches or
        /// overlaps so that `covered` stays merged and ordered.
        mutating func cover(_ start: Int, _ end: Int) {
            var low = start
            var high = end
            var merged: [(start: Int, end: Int)] = []
            merged.reserveCapacity(covered.count + 1)
            var placed = false
            for range in covered {
                if range.end < low {
                    merged.append(range)
                } else if range.start > high {
                    if !placed {
                        merged.append((start: low, end: high))
                        placed = true
                    }
                    merged.append(range)
                } else {
                    low = min(low, range.start)
                    high = max(high, range.end)
                }
            }
            if !placed { merged.append((start: low, end: high)) }
            covered = merged
        }

        /// Whether every byte of `[start, end)` is already here.
        func has(_ start: Int, _ end: Int) -> Bool {
            covered.contains { $0.start <= start && end <= $0.end }
        }

        /// Every byte from zero to `total` present, rather than merely that
        /// many bytes having been received -- and none past it. A picture's
        /// last fragment ends it, so bytes beyond `total` are another
        /// picture's, or this one's from past the 16 MiB the 3-byte offset can
        /// address, wrapped round to the start: a picture that size whose one
        /// fragment crossing the boundary was lost assembled as a small
        /// corrupt one and went to the decoder as an IDR.
        var isComplete: Bool {
            guard total >= 0, covered.count == 1, let only = covered.first else {
                return false
            }
            return only.start == 0 && only.end == total
        }
    }

    private var building: [UInt32: Assembly] = [:]
    /// Pictures already emitted or given up on, so a straggler fragment does not
    /// start a fresh assembly that then times out and asks for a keyframe.
    private var finished: Set<UInt32> = []
    private var highestSeen: UInt32 = 0
    /// The buffer of the last picture that completed or was retired, kept so
    /// the next picture does not allocate half a megabyte. It is not cleared:
    /// a picture is emitted only once `covered` spans all of [0, total), and
    /// `covered` records only what this picture's own fragments wrote.
    private var spare: [UInt8]?

    /// The next picture to hand on, with `repairs`: it and those after it are
    /// repaired and handed on in order. Nil while only a keyframe would do.
    private var nextDue: UInt32?
    /// Pictures that are whole and wait for an earlier one, and their bytes.
    private var waiting: [UInt32: Picture] = [:]
    private var waitingBytes = 0
    /// The highest packet counter that brought video.
    private var newestCounter: UInt64 = 0

    public init(codec: VideoCodec = .h264, repairs: Bool = false) {
        self.codec = codec
        self.repairs = repairs
    }

    private func isRepairable(_ frameId: UInt32) -> Bool {
        guard let nextDue else { return false }
        return frameId >= nextDue
    }

    /// A picture is open that will be asked about, or asked about again, or
    /// given up, by the clock: call `tick` every few milliseconds.
    public var needsClock: Bool { nextDue != nil && !building.isEmpty }

    private func takeBuffer() -> [UInt8] {
        if let buffer = spare {
            spare = nil
            return buffer
        }
        return [UInt8](repeating: 0, count: 512 * 1024)
    }

    private func recycle(_ bytes: [UInt8]) {
        // A picture of which nothing ever came has no buffer to give back.
        if !bytes.isEmpty { spare = bytes }
    }

    /// One video packet's plaintext, and the counter the packet had: the order
    /// the host sent it in, which is what tells a lost one from a late one.
    public func ingest(_ plaintext: Data, counter: UInt64 = 0) {
        guard plaintext.count > 16 else { return }
        plaintext.withUnsafeBytes { ingest($0, counter: counter) }
    }

    private func ingest(_ b: UnsafeRawBufferPointer, counter: UInt64) {
        guard b[0] == SMT.typeVideo else { return }

        let flags = b[1]
        let frameId = (UInt32(b[4]) << 24) | (UInt32(b[5]) << 16)
                    | (UInt32(b[6]) << 8) | UInt32(b[7])
        let fragOff = (Int(b[8]) << 16) | (Int(b[9]) << 8) | Int(b[10])
        let payloadCount = b.count - 16
        newestCounter = max(newestCounter, counter)
        guard payloadCount > 0, finished.contains(frameId) == false else { return }

        // A gap in the frame ids is a picture lost WHOLE. An assembly only
        // exists once a fragment of it arrives, so a one- or two-datagram
        // P-frame -- typing, a cursor blink -- that lost every datagram was
        // never retired, never reported, and the pictures after it were decoded
        // against a reference that was not there. Ids are consecutive per
        // encoder pass, and a single paced path barely reorders, so a jump is
        // damage. Not when the jump lands on an IDR: that is the host starting
        // over after dropping pictures itself, and the IDR is the repair. They
        // are also monotonic within a session, so a lower id is a wrap or a
        // restart and must not be reported as a gap.
        let stamp = clock()
        if highestSeen > 0, frameId > highestSeen,
           frameId &- highestSeen > 1, flags & SMT.flagIdr == 0 {
            let missing = frameId &- highestSeen &- 1
            if nextDue != nil, missing <= VideoRepair.maxLostWhole {
                // To be asked for like any other gap: pictures of which
                // nothing has come yet.
                for gap in 1...missing where building[highestSeen &+ gap] == nil {
                    makeRoom(forOneMore: true, bytes: 0)
                    building[highestSeen &+ gap] = Assembly(bytes: [], lastSeen: stamp)
                }
            } else {
                for gap in 1...min(missing, 64) {
                    let lost = highestSeen &+ gap
                    if building[lost] == nil, finished.insert(lost).inserted {
                        damaged &+= 1
                        onDamaged?(lost)
                    }
                }
                if nextDue != nil { startOver() }
            }
        }
        if frameId > highestSeen { highestSeen = frameId }
        if flags & SMT.flagIdr != 0 { onIdrFragment?(frameId) }

        let end = fragOff + payloadCount
        if end > Self.maxPictureBytes {
            // Past what the wire format can address, so refuse the whole
            // picture and say so. Assembling the part that fits would hand the
            // decoder a picture with a hole where the rest belongs.
            giveUp(frameId)
            return
        }
        // Room for it first, while every picture is where giving one up can
        // find it: see `giveUp`.
        if building[frameId] == nil {
            makeRoom(forOneMore: true, bytes: 0)
            building[frameId] = Assembly(bytes: [], lastSeen: stamp)
        }
        // A keyframe on its way: from here on pictures are worth repairing.
        if repairs, nextDue == nil, flags & SMT.flagIdr != 0 { nextDue = frameId }
        if building[frameId]?.bytes.isEmpty == true {
            building[frameId]?.bytes = takeBuffer()
        }
        if let have = building[frameId]?.bytes.count, end > have {
            // Grow rather than give up. The starting 512 KB is twelve times a
            // 40 KB frame and twice a large IDR, so this reallocation is off
            // the ordinary path; doubling keeps it off it for a stream whose
            // pictures are consistently larger, rather than reallocating once
            // per fragment as the offsets climb.
            let grown = min(Self.maxPictureBytes, max(end, have * 2))
            makeRoom(forOneMore: false, bytes: grown, besides: frameId)
            building[frameId]?.bytes.append(contentsOf:
                repeatElement(UInt8(0), count: grown - have))
        }

        // Taken OUT of the dictionary, not read from it. A read leaves the
        // dictionary sharing the buffer, so the write below copies all of it —
        // half a megabyte per fragment, about a gigabyte a second at 20 Mbit/s,
        // on the receive thread. Every path below puts it back or retires it.
        // Taken OUT of the dictionary, not read from it. A read leaves the
        // dictionary sharing the buffer, so the write below copies all of it —
        // half a megabyte per fragment, about a gigabyte a second at 20 Mbit/s,
        // on the receive thread. Every path below puts it back or retires it.
        guard var assembly = building.removeValue(forKey: frameId) else {
            // Making room gave up a picture this one refers to, and it with it.
            return
        }
        let isResent = flags & SMT.flagResent != 0
        let isLast = flags & SMT.flagFrameEnd != 0
        if isResent, !assembly.has(fragOff, end) { assembly.isMended = true }
        assembly.bytes.withUnsafeMutableBytes { destination in
            destination.baseAddress!.advanced(by: fragOff)
                .copyMemory(from: b.baseAddress!.advanced(by: 16), byteCount: payloadCount)
        }
        assembly.cover(fragOff, end)
        assembly.lastSeen = stamp
        if flags & SMT.flagIdr != 0 { assembly.isIdr = true }
        if isLast { assembly.total = end }
        if repairs {
            assembly.gaps.arrived(fragOff, end, isLast: isLast, resent: isResent,
                                  counter: counter, now: stamp)
        }

        if assembly.isComplete {
            // The host's flag, or the picture's own first slice. The flag
            // follows the encoder's clean-point mark, which is a per-driver
            // courtesy; an HEVC IRAP picture it missed would otherwise reach
            // the hold as a P-frame, be kept from the decoder for following a
            // loss, and leave the hold asking for the keyframe it had just
            // been sent. The first kilobyte holds the parameter sets and the
            // first slice header of any picture this stream carries.
            if !assembly.isIdr {
                assembly.isIdr = VideoNAL.isKeyframe(
                    codec, annexB: Data(assembly.bytes[0..<min(assembly.total, 1024)]))
            }
            let picture = Picture(
                frameId: frameId,
                bytes: Data(assembly.bytes[0..<assembly.total]),
                isIdr: assembly.isIdr)
            recycle(assembly.bytes)
            finished.insert(frameId)
            if assembly.isMended { repaired &+= 1 }
            // Every older picture still being built is given up on FIRST, and
            // reported before this one is handed on. The host sends pictures one
            // after another, so an older one that is still open when a newer one
            // has finished has lost a fragment that is not coming. Leaving it to
            // the idle timer was the most common loss of all -- one datagram of
            // a moving picture -- decoded wrongly: the timer cannot fire until
            // 25 ms after that picture's last fragment, the next picture has
            // finished well before then, and it went to the decoder against a
            // reference that never arrived. VideoToolbox does not call that an
            // error; it shows a smeared picture, and the hold that the late
            // report then set kept exactly that picture on screen until the
            // keyframe came. Reported first, the hold is already on when this
            // picture arrives at it.
            //
            // Silently when this picture is an IDR: nothing after an IDR refers
            // to anything before it, so there is nothing to repair and a report
            // would only ask for another keyframe and hold the one that just
            // arrived.
            //
            // And not at all when an older one is worth waiting for: this one
            // then waits behind it.
            if !picture.isIdr, isRepairable(frameId) {
                waiting[frameId] = picture
                waitingBytes += picture.bytes.count
                handOnWaiting()
                if let nextDue, waiting.count > Self.maxWaiting { giveUp(nextDue) }
            } else {
                retire(olderThan: frameId, reporting: !picture.isIdr)
                if repairs, picture.isIdr, nextDue.map({ frameId >= $0 }) ?? true {
                    dropWaiting(olderThan: frameId)
                    nextDue = frameId &+ 1
                }
                handOn(picture)
                handOnWaiting()
            }
        } else {
            building[frameId] = assembly
        }
        // Nothing to do, and next to nothing done, while nothing is missing.
        if needsClock,
           building.contains(where: { $0.key < frameId || !$0.value.gaps.isEmpty }) {
            // The host sends one picture after another, so whatever has not
            // come of an older one was lost, or is only just behind.
            for older in building.keys.filter({ $0 < frameId && isRepairable($0) }) {
                building[older]?.gaps.restIsLost(counter: counter, now: stamp)
            }
            askForMissing(quiet: false, now: stamp)
        }
        pruneFinished()
    }

    /// Retire assemblies that have gone quiet, and ask for what they are
    /// missing where the host sends it again. Called from the receive loop's
    /// idle path, so it costs nothing while packets are arriving.
    ///
    /// `quiet` is whether the socket had nothing waiting to be read. A picture
    /// that can be repaired is judged by the clock only then: with something
    /// queued, the time that has passed may be this side's own delay.
    public func tick(quiet: Bool = true) {
        guard !building.isEmpty else { return }
        let stamp = clock()
        for frameId in building.keys.sorted() {
            // Read a field at a time: a copy of the assembly would share its
            // buffer, and the next write would copy all of it.
            guard let lastSeen = building[frameId]?.lastSeen else { continue }
            let idleMs = KeyframeHold.millis(from: lastSeen, to: stamp)
            guard isRepairable(frameId) else {
                if idleMs > idleTimeoutMs { giveUp(frameId) }
                continue
            }
            guard quiet else { continue }
            if idleMs >= VideoRepair.tailIdleMs {
                building[frameId]?.gaps.restIsLost(counter: nil, now: stamp)
            }
            let gaps = building[frameId]?.gaps
            if gaps?.isHopeless(roundTripMs: roundTripMs, now: stamp) == true
                // Nothing to ask for and still not a picture: bytes past its
                // own end, which no request can mend.
                || (gaps?.isEmpty == true && idleMs > idleTimeoutMs) {
                giveUp(frameId)
            }
        }
        if needsClock { askForMissing(quiet: quiet, now: stamp) }
        pruneFinished()
    }

    /// Ask for every gap that is due, in one go.
    private func askForMissing(quiet: Bool, now: UInt64) {
        var ranges: [VideoRange] = []
        for frameId in building.keys.sorted()
        where isRepairable(frameId) && building[frameId]?.gaps.isEmpty == false {
            let due = building[frameId]?.gaps.due(newest: newestCounter, quiet: quiet,
                                                  roundTripMs: roundTripMs, now: now) ?? []
            guard !due.isEmpty else { continue }
            ranges += due.map { VideoRange(frameId: frameId, start: $0.start, end: $0.end) }
            if building[frameId]?.wasAsked == false {
                building[frameId]?.wasAsked = true
                asked &+= 1
            }
        }
        if !ranges.isEmpty { onMissing?(ranges) }
    }

    private func handOn(_ picture: Picture) {
        complete &+= 1
        onPicture?(picture)
    }

    /// Hand on the pictures that were waiting, as far as they go.
    private func handOnWaiting() {
        while let due = nextDue {
            if let picture = waiting.removeValue(forKey: due) {
                waitingBytes -= picture.bytes.count
                nextDue = due &+ 1
                handOn(picture)
            } else if finished.contains(due) {
                // Given up while an older one was still waited for.
                startOver()
            } else {
                return
            }
        }
    }

    /// Whole pictures a keyframe has overtaken. They arrived, so they are not
    /// damage; nobody will see them.
    private func dropWaiting(olderThan frameId: UInt32) {
        for older in waiting.keys.filter({ $0 < frameId }) {
            if let picture = waiting.removeValue(forKey: older) {
                waitingBytes -= picture.bytes.count
                complete &+= 1
            }
        }
    }

    /// This picture will never be whole.
    private func giveUp(_ frameId: UInt32) {
        let mattered = isRepairable(frameId)
        if let assembly = building.removeValue(forKey: frameId) { recycle(assembly.bytes) }
        finished.insert(frameId)
        damaged &+= 1
        onDamaged?(frameId)
        if mattered { startOver() }
    }

    /// A picture the next ones refer to is gone, so there is nothing to repair
    /// before the next keyframe: the one already on its way, if there is one.
    ///
    /// What waited is handed on all the same, as it would have been without
    /// `repairs`: it is the caller that knows to keep it from the decoder.
    private func startOver() {
        nextDue = building.filter { $0.value.isIdr }.keys.min()
        let before = nextDue ?? .max
        for frameId in building.keys.sorted()
        where frameId < before && building[frameId]?.gaps.isEmpty == false {
            if let assembly = building.removeValue(forKey: frameId) { recycle(assembly.bytes) }
            finished.insert(frameId)
            damaged &+= 1
            onDamaged?(frameId)
        }
        for frameId in waiting.keys.sorted() where frameId < before {
            if let picture = waiting.removeValue(forKey: frameId) {
                waitingBytes -= picture.bytes.count
                handOn(picture)
            }
        }
    }

    /// Give up on every picture older than `frameId` that is still being built.
    /// Each one counts as damaged; `reporting` says whether it is also passed to
    /// `onDamaged`, oldest first.
    private func retire(olderThan frameId: UInt32, reporting: Bool) {
        let older = building.keys.filter { $0 < frameId }.sorted()
        for lost in older {
            if let assembly = building.removeValue(forKey: lost) { recycle(assembly.bytes) }
            finished.insert(lost)
            damaged &+= 1
            if reporting { onDamaged?(lost) }
        }
    }

    /// Pictures being assembled, and the bytes they hold; for the tests.
    var assemblingCount: Int { building.count }
    var bufferedBytes: Int { building.values.reduce(0) { $0 + $1.bytes.count } }

    /// Give up the oldest assemblies until one more fits under
    /// `maxAssemblies` (when `forOneMore`) and `bytes` more fit under
    /// `maxBufferedBytes`. Never the picture in hand, `besides`.
    private func makeRoom(forOneMore: Bool, bytes: Int, besides: UInt32? = nil) {
        func oldest() -> UInt32? {
            building.filter { $0.key != besides }
                .min { ($0.value.lastSeen, $0.key) < ($1.value.lastSeen, $1.key) }?.key
        }
        func buffered() -> Int {
            building.reduce(waitingBytes) { $0 + ($1.key == besides ? 0 : $1.value.bytes.count) }
        }
        while (forOneMore && building.count >= Self.maxAssemblies)
                || buffered() + bytes > Self.maxBufferedBytes {
            guard let oldest = oldest() else { break }
            giveUp(oldest)
        }
    }

    private func pruneFinished() {
        guard finished.count > 512 else { return }
        let floor = highestSeen > 256 ? highestSeen - 256 : 0
        finished = finished.filter { $0 >= floor }
    }

}
