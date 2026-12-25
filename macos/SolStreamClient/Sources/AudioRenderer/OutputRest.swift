import Foundation

/// When the Mac's sound output may stop for want of anything to play, and
/// when it has to start again.
///
/// A running output unit keeps the whole Mac from sleeping, silent or not:
/// macOS takes it for music. A stream left open over a PC that had been shut
/// down, or one with nothing playing, held the Mac awake all night after the
/// display had gone to sleep. So after `quiet` of silence -- no packets, or
/// packets of nothing, which is what a PC sending one app's sound sends
/// between sounds -- the unit is stopped, and the first sound starts it.
///
/// Pure, for the tests: the renderer tells it what arrives and does what it
/// says.
struct OutputRest: Equatable {
    /// Long enough that the gap between two tracks, or two lines of a film,
    /// never stops it: a start costs the first sound some milliseconds.
    static let quiet: UInt64 = 15_000_000_000

    enum Packet: Equatable {
        /// Play it.
        case play
        /// Silence, with the output stopped: there is nothing to do with it.
        case drop
        /// The first sound after a rest: start the output, and play it.
        case wake
    }

    private(set) var isResting = false
    private var lastSound: UInt64

    init(startedAt: UInt64 = 0) { lastSound = startedAt }

    /// A packet has arrived, of sound or of silence.
    mutating func packet(isSound: Bool, at now: UInt64) -> Packet {
        guard isSound else { return isResting ? .drop : .play }
        lastSound = now
        guard isResting else { return .play }
        isResting = false
        return .wake
    }

    /// Asked every few seconds: true when the output is to stop now.
    mutating func rests(at now: UInt64) -> Bool {
        guard !isResting, now > lastSound, now - lastSound >= Self.quiet else { return false }
        isResting = true
        return true
    }
}
