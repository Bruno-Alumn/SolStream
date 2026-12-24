import Foundation

/// Frames waiting for the decoder, in the order they came.
///
/// Every frame but an IDR builds on the one before, so none is skipped: an IDR
/// replaces whatever still waits -- nothing before it is needed any more --
/// and a backlog the decoder cannot catch up with is dropped whole, after which
/// nothing is let through until the next IDR, which the caller asks for.
struct PendingFrames {
    /// More than this waiting is a decoder that has stalled -- a rebuild after
    /// a wake, a hardware queue that will not empty -- not one a frame behind.
    static let maxBacklog = 8
    /// If the oldest of them has waited this long. A picture made whole by
    /// what the host sent again lets go of all those behind it at once, a
    /// dozen at 60 a second, and the decoder is through them in a few frames'
    /// time: dropping them for the keyframe that costs undid the repair.
    static let staleAfter: TimeInterval = 0.1
    /// However new they are.
    static let mostWaiting = 64

    enum Verdict: Equatable { case queued, droppedFrame, droppedBacklog }

    private(set) var frames: [(data: Data, isIdr: Bool)] = []
    /// When each of `frames` came.
    private var since: [TimeInterval] = []
    private var waitingForIdr = false
    private var stopped = false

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
        if frames.count >= Self.mostWaiting
            || (frames.count >= Self.maxBacklog && now - since[0] >= Self.staleAfter) {
            removeAll()
            waitingForIdr = true
            return .droppedBacklog
        }
        frames.append((data, false))
        since.append(now)
        return .queued
    }

    private mutating func removeAll() {
        frames.removeAll()
        since.removeAll()
    }

    mutating func takeAll() -> [(data: Data, isIdr: Bool)] {
        defer { removeAll() }
        return frames
    }

    /// The next frame, or nil. One at a time, so what waits is all there is
    /// behind the decoder -- the backlog counts it truly -- and a stop drops
    /// everything not yet started.
    mutating func takeNext() -> (data: Data, isIdr: Bool)? {
        guard !frames.isEmpty else { return nil }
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
