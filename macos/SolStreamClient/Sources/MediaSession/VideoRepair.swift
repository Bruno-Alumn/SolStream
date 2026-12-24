// VideoRepair.swift — which bytes of a picture were lost, and when to ask the
// host to send them again.
//
// One lost datagram used to spoil its picture and every picture after it until
// a new keyframe: see KeyframeHold. A host that keeps what it has sent (see
// windows/SolStreamAgent/media/video_resend.h, which has the request's layout)
// can be asked for just the missing bytes, a round trip instead of a frozen
// picture. These are the rules for asking, kept apart from the reassembly's
// buffers and the client's socket so that each is a function of byte offsets,
// packet counters and clock readings.

import Foundation

/// Bytes `start..<end` of one picture.
public struct VideoRange: Equatable, Sendable {
    public var frameId: UInt32
    public var start: Int
    public var end: Int

    public init(frameId: UInt32, start: Int, end: Int) {
        self.frameId = frameId
        self.start = start
        self.end = end
    }
}

enum VideoRepair {
    /// As a range's end: to the end of the picture, wherever that is. The most
    /// a three-byte offset can say, and the longest picture the host sends.
    static let toEnd = 0xFF_FFFF
    /// Ranges in one request.
    static let maxRanges = 32

    /// A gap is a loss, and not a datagram overtaken on the way, once this many
    /// sent after it have arrived. QUIC's figure (RFC 9002, 6.1.1).
    static let reorderPackets: UInt64 = 3
    /// Or this long after it was noticed, when no more come: the pacer has the
    /// next datagram out within a millisecond or so.
    static let reorderMs: Double = 5
    /// A picture whose next datagram has not come this long after its last one
    /// has lost the rest, when nothing sent later has said so first. Twice the
    /// pacer's longest slot, which is 5 ms at 1 Mbit/s.
    static let tailIdleMs: Double = 10
    /// The round trip to go on before one has been measured. Too long costs
    /// a second request a little later; too short, a datagram sent twice.
    static let unmeasuredRttMs: Double = 100
    /// Waiting on repairs holds the picture still, and past this a keyframe is
    /// the better answer.
    static let patienceMs: Double = 200
    /// More pictures than this lost whole, one after another, is the link
    /// having gone away rather than a datagram lost: a keyframe is smaller
    /// than all of them.
    static let maxLostWhole: UInt32 = 8

    /// When what was asked for and has not come is asked for again: a round
    /// trip, and room for jitter and for its turn in the host's pacer.
    static func reaskMs(roundTripMs: Double?) -> Double {
        let rtt = roundTripMs ?? unmeasuredRttMs
        return rtt + max(10, rtt / 4)
    }

    /// How long after noticing a gap it is waited for: four requests' worth,
    /// but no longer than `patienceMs`, and always long enough for one.
    static func giveUpMs(roundTripMs: Double?) -> Double {
        let again = reaskMs(roundTripMs: roundTripMs)
        return max(again, min(again * 4, patienceMs))
    }

    /// Up to `maxRanges` ranges as one request's plaintext.
    static func request(_ ranges: ArraySlice<VideoRange>) -> Data {
        var packet = Data(capacity: 4 + ranges.count * 10)
        packet.append(SMT.typeResend)
        packet.append(UInt8(ranges.count))
        packet.append(0)
        packet.append(0)
        for range in ranges {
            packet.append(SMTPacket.be(UInt64(range.frameId), 4))
            packet.append(SMTPacket.be(UInt64(range.start), 3))
            packet.append(SMTPacket.be(UInt64(range.end), 3))
        }
        return packet
    }

    /// `ranges` as however many requests they take.
    static func requests(_ ranges: [VideoRange]) -> [Data] {
        stride(from: 0, to: ranges.count, by: maxRanges).map {
            request(ranges[$0..<min($0 + maxRanges, ranges.count)])
        }
    }
}

/// The gaps in one picture still arriving.
struct VideoGaps {
    private struct Gap {
        var start: Int
        var end: Int
        /// When something arrived that was sent after it, and that packet's
        /// counter.
        var noticedAt: UInt64
        var noticedBy: UInt64
        var askedAt: UInt64?
    }

    private var gaps: [Gap] = []
    /// The end of the furthest byte that has arrived. Below it, whatever is
    /// not in `gaps` is here.
    private var frontier = 0
    /// Everything there is of the picture is either here or in `gaps`: its
    /// last datagram came, or the rest is a gap to `VideoRepair.toEnd`.
    private var whole = false

    /// Nothing is known to be missing. The rest may still be on its way.
    var isEmpty: Bool { gaps.isEmpty }

    /// Bytes `start..<end` are here. `isLast` when the picture ends with them,
    /// and `resent` when the host sent them because they were asked for.
    mutating func arrived(_ start: Int, _ end: Int, isLast: Bool, resent: Bool,
                          counter: UInt64, now: UInt64) {
        var left: [Gap] = []
        left.reserveCapacity(gaps.count + 1)
        for gap in gaps {
            guard start < gap.end, end > gap.start else {
                left.append(gap)
                continue
            }
            if gap.start < start {
                var before = gap
                before.end = start
                left.append(before)
            }
            guard gap.end > end else { continue }
            if gap.end == VideoRepair.toEnd, !resent {
                // The rest was given up for lost and is still being sent for
                // the first time -- a slow or a stalled link. What follows
                // this has yet to be missed.
                whole = false
                frontier = end
                continue
            }
            // Sent again in order, so the rest of it is right behind.
            var after = gap
            after.start = end
            if after.askedAt != nil { after.askedAt = now }
            left.append(after)
        }
        gaps = left
        if !whole {
            if start > frontier {
                gaps.append(Gap(start: frontier, end: start, noticedAt: now, noticedBy: counter))
            }
            frontier = max(frontier, end)
        }
        if isLast {
            whole = true
            gaps = gaps.compactMap { gap in
                var gap = gap
                gap.end = min(gap.end, end)
                return gap.start < gap.end ? gap : nil
            }
        }
    }

    /// Whatever has not come of this picture by now was lost: a datagram of a
    /// later one arrived (`counter`), and the host sends them one after
    /// another. Or none did, and it has been quiet too long: no counter, so
    /// that every packet there is came after it and it is asked for at once.
    mutating func restIsLost(counter: UInt64?, now: UInt64) {
        guard !whole, frontier < VideoRepair.toEnd else { return }
        whole = true
        gaps.append(Gap(start: frontier, end: VideoRepair.toEnd,
                        noticedAt: now, noticedBy: counter ?? 0))
    }

    /// The gaps to ask for now, which are then taken as asked for.
    ///
    /// `newest` is the highest packet counter that has arrived. `quiet` says
    /// nothing is waiting in the socket: with something there, time that has
    /// passed is this side's own delay and says nothing about the host's.
    mutating func due(newest: UInt64, quiet: Bool, roundTripMs: Double?,
                      now: UInt64) -> [(start: Int, end: Int)] {
        var out: [(start: Int, end: Int)] = []
        for index in gaps.indices {
            let gap = gaps[index]
            let isDue: Bool
            if let askedAt = gap.askedAt {
                isDue = quiet && KeyframeHold.millis(from: askedAt, to: now)
                    >= VideoRepair.reaskMs(roundTripMs: roundTripMs)
            } else {
                // It was sent before the datagram that gave it away, which is
                // the first of those sent after it.
                isDue = newest >= gap.noticedBy + VideoRepair.reorderPackets - 1
                    || (quiet && KeyframeHold.millis(from: gap.noticedAt, to: now)
                        >= VideoRepair.reorderMs)
            }
            if isDue {
                gaps[index].askedAt = now
                out.append((gap.start, gap.end))
            }
        }
        return out
    }

    /// Some of it has been missing longer than it is worth waiting for.
    func isHopeless(roundTripMs: Double?, now: UInt64) -> Bool {
        let limit = VideoRepair.giveUpMs(roundTripMs: roundTripMs)
        return gaps.contains { KeyframeHold.millis(from: $0.noticedAt, to: now) >= limit }
    }
}
