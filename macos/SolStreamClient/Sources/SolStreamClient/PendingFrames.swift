import Foundation

/// Frames waiting for the decoder, in the order they came.
///
/// Every frame but an IDR builds on the one before, so none is skipped: an IDR
/// replaces whatever still waits -- nothing before it is needed any more --
/// and a backlog the decoder cannot catch up with is dropped whole, after which
/// nothing is let through until the next IDR, which the caller asks for.
///
/// Catching up is the cheaper by far. An M1 Max is through a 3600x2338 picture
/// in 4 ms, so eight that waited are a thirtieth of a second. The IDR is a
/// round trip, up to the 200 ms the host keeps between two of them, and some
/// 350 kB to send, with the picture still for all of it. Dropped at eight, as
/// they were, a hiccup of an eighth of a second became a freeze several times
/// as long, about once in every hour of streaming.
struct PendingFrames {
    /// Fewer than this waiting are never dropped, however long they have.
    static let maxBacklog = 8
    /// The decoder is behind once the oldest has waited this long.
    static let behindAfter: TimeInterval = 0.1
    /// And has stalled for good, or as good as, once it has waited this long:
    /// from here an IDR is as quick as catching up.
    static let hopelessAfter: TimeInterval = 0.5
    /// Or once it has been behind this long without a break: a decoder slower
    /// than the stream never catches up, and the picture would only get later.
    static let longestBehind: TimeInterval = 1
    /// However new they are.
    static let mostWaiting = 64

    enum Verdict: Equatable { case queued, droppedFrame, droppedBacklog }

    private(set) var frames: [(data: Data, isIdr: Bool)] = []
    /// When each of `frames` came.
    private var since: [TimeInterval] = []
    private var waitingForIdr = false
    private var stopped = false
    /// Since when the decoder has been behind; nil while it keeps up.
    private var behindSince: TimeInterval?

    /// How many times it fell behind and caught up, and the longest any
    /// picture waited meanwhile: for the line at the end of a session.
    private(set) var timesCaughtUp = 0
    private(set) var longestWait: TimeInterval = 0
    /// What the last `.droppedBacklog` dropped, and how long the oldest of it
    /// had waited.
    private(set) var lastDropped: (frames: Int, waited: TimeInterval) = (0, 0)

    var hasFrames: Bool { !frames.isEmpty }

    mutating func push(_ data: Data, isIdr: Bool,
                       now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Verdict {
        guard !stopped else { return .droppedFrame }
        if isIdr {
            removeAll()
            waitingForIdr = false
            frames.append((data, true))
            since.append(now)
            return .queued
        }
        if waitingForIdr { return .droppedFrame }
        noteWait(now)
        if isHopeless(now) {
            lastDropped = (frames.count, now - since[0])
            removeAll()
            waitingForIdr = true
            return .droppedBacklog
        }
        frames.append((data, false))
        since.append(now)
        return .queued
    }

    private func isHopeless(_ now: TimeInterval) -> Bool {
        if frames.count >= Self.mostWaiting { return true }
        guard frames.count >= Self.maxBacklog, let behindSince else { return false }
        return now - since[0] >= Self.hopelessAfter
            || now - behindSince >= Self.longestBehind
    }

    /// Whether the decoder is behind, by what has waited longest.
    private mutating func noteWait(_ now: TimeInterval) {
        if let oldest = since.first, now - oldest >= Self.behindAfter {
            longestWait = max(longestWait, now - oldest)
            if behindSince == nil { behindSince = now }
        } else if behindSince != nil {
            behindSince = nil
            timesCaughtUp += 1
        }
    }

    private mutating func removeAll() {
        frames.removeAll()
        since.removeAll()
        behindSince = nil
    }

    mutating func takeAll() -> [(data: Data, isIdr: Bool)] {
        defer { removeAll() }
        return frames
    }

    /// The next frame, or nil. One at a time, so what waits is all there is
    /// behind the decoder -- the backlog counts it truly -- and a stop drops
    /// everything not yet started.
    mutating func takeNext(now: TimeInterval = ProcessInfo.processInfo.systemUptime)
        -> (data: Data, isIdr: Bool)? {
        guard !frames.isEmpty else { return nil }
        noteWait(now)
        defer { noteWait(now) }
        since.removeFirst()
        return frames.removeFirst()
    }

    /// IDRs queued and not yet handed to the decoder.
    var idrWaiting: Bool { frames.contains { $0.isIdr } }

    /// No more frames, and those waiting are dropped.
    mutating func stop() {
        stopped = true
        removeAll()
    }
}
