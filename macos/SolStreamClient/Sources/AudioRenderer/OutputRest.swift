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
/// Only while it is `allowed`: a stream somebody is watching keeps the Mac
/// awake itself, and a headset that takes a second to start would be late for
/// the first line after a quiet scene.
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
    private(set) var isAllowed: Bool
    private var lastSound: UInt64

    init(startedAt: UInt64 = 0, allowed: Bool = false) {
        lastSound = startedAt
        isAllowed = allowed
    }

    /// The output has been built anew, and runs. What was last heard stays: a
    /// dead one built every few seconds would otherwise never rest. But one
    /// that has only now come to run is given time to begin.
    mutating func restarted(at now: UInt64) {
        isResting = false
        let spare = Self.quiet - OutputWake.patience
        lastSound = lastSound == 0 ? now : max(lastSound, now > spare ? now - spare : 0)
    }

    /// True when the output has to start again at once: resting is over.
    mutating func allow(_ allowed: Bool, at now: UInt64 = 0) -> Bool {
        isAllowed = allowed
        guard isResting, !allowed else { return false }
        isResting = false
        if now > 0 { lastSound = max(lastSound, now) }
        return true
    }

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
        guard isAllowed, !isResting, now > lastSound, now - lastSound >= Self.quiet else { return false }
        isResting = true
        return true
    }
}

/// Whether an output just started came to life, told by whether the
/// device has asked for anything since.
///
/// Pure, as `OutputRest` is.
struct OutputWake: Equatable {
    /// Longer than the slowest speaker takes to start, an AirPlay one -- it
    /// is thought. So twice as long after each one given up, up to 24 s: one
    /// slower still was otherwise stopped just short every time. No longer,
    /// for one that will not start is waited for as long once others would.
    static let patience: UInt64 = 6_000_000_000

    /// Starts given up in a row.
    private var failures: UInt64 = 0

    /// When the output was started, until the device has asked for something.
    private var since: UInt64 = 0

    /// The output is being started. When the last start never came to
    /// anything either, it is counted from that one: between short sounds the
    /// output rests again before the time is up, and each used to be waited
    /// for anew, and none heard.
    /// - Parameter asked: whether the device had asked since that last one.
    mutating func started(asked: Bool, at now: UInt64) {
        if asked { failures = 0 }
        if since == 0 || asked { since = now }
    }

    /// A new output is being started, which has asked for nothing yet.
    mutating func built(at now: UInt64) { since = now }

    /// Whether it is to be given up, and built anew.
    mutating func failed(asked: Bool, at now: UInt64) -> Bool {
        guard since != 0 else { return false }
        if asked {
            since = 0
            failures = 0
            return false
        }
        guard now > since, now - since > Self.patience << min(failures, 2) else { return false }
        since = 0
        failures += 1
        return true
    }
}
