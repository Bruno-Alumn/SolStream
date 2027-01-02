import XCTest
@testable import AudioRenderer

/// The sound output rests when there is nothing to play, and never while
/// there is.
final class OutputRestTests: XCTestCase {
    private let second: UInt64 = 1_000_000_000

    func testItRestsAfterALongSilenceAndNotBefore() {
        var rest = OutputRest(startedAt: 100 * second, allowed: true)
        XCTAssertFalse(rest.rests(at: 114 * second))
        XCTAssertTrue(rest.rests(at: 115 * second))
        XCTAssertTrue(rest.isResting)
        XCTAssertFalse(rest.rests(at: 120 * second), "stopped twice")
    }

    /// Built anew again and again, under silence that keeps arriving.
    func testAnOutputBuiltAnewStillRests() {
        var rest = OutputRest(allowed: true)
        rest.restarted(at: 100 * second)
        XCTAssertFalse(rest.rests(at: 105 * second))
        rest.restarted(at: 107 * second)
        XCTAssertFalse(rest.rests(at: 114 * second))
        XCTAssertTrue(rest.rests(at: 116 * second))
        // Long after the last sound, it is not stopped before it has begun.
        rest.restarted(at: 200 * second)
        XCTAssertFalse(rest.rests(at: 205 * second))
        XCTAssertTrue(rest.rests(at: 206 * second))
    }

    /// Packets of silence, as one app's sound sends between sounds, do not
    /// keep it going, and are not queued up while it rests.
    func testSilenceArrivingIsStillSilence() {
        var rest = OutputRest(startedAt: 0, allowed: true)
        for time in 1...14 {
            XCTAssertEqual(rest.packet(isSound: false, at: UInt64(time) * second), .play)
        }
        XCTAssertTrue(rest.rests(at: 15 * second))
        XCTAssertEqual(rest.packet(isSound: false, at: 16 * second), .drop)
    }

    func testTheFirstSoundWakesItOnce() {
        var rest = OutputRest(startedAt: 0, allowed: true)
        XCTAssertTrue(rest.rests(at: 20 * second))
        XCTAssertEqual(rest.packet(isSound: true, at: 30 * second), .wake)
        XCTAssertEqual(rest.packet(isSound: true, at: 30 * second), .play)
        XCTAssertFalse(rest.isResting)
        XCTAssertFalse(rest.rests(at: 44 * second), "counted from before the sound")
        XCTAssertTrue(rest.rests(at: 45 * second))
    }

    func testSoundKeepsItGoing() {
        var rest = OutputRest(startedAt: 0, allowed: true)
        for time in stride(from: UInt64(5), to: 100, by: 10) {
            XCTAssertEqual(rest.packet(isSound: true, at: time * second), .play)
            XCTAssertFalse(rest.rests(at: (time + 9) * second))
        }
    }

    /// The clock read on another thread a moment earlier than the last sound.
    func testAClockABitBehindIsNoLongSilence() {
        var rest = OutputRest(startedAt: 0, allowed: true)
        _ = rest.packet(isSound: true, at: 50 * second)
        XCTAssertFalse(rest.rests(at: 49 * second))
    }

    /// Somebody is watching: a slow headset would be late for the next line.
    func testItNeverRestsWhileItMayNot() {
        var rest = OutputRest(startedAt: 0)
        XCTAssertFalse(rest.rests(at: 100 * second))
        XCTAssertFalse(rest.allow(true))
        XCTAssertTrue(rest.rests(at: 101 * second))
        XCTAssertTrue(rest.allow(false), "the window is back, and the output still stopped")
        XCTAssertFalse(rest.isResting)
        XCTAssertFalse(rest.allow(false))
    }

    /// Waking via `allow(false, at:)` updates `lastSound` so re-allowing rest
    /// right afterward does not immediately re-rest off a stale timestamp.
    func testWakingViaAllowFalseResetsQuietClock() {
        var rest = OutputRest(startedAt: 0, allowed: true)
        XCTAssertTrue(rest.rests(at: 20 * second))
        XCTAssertTrue(rest.allow(false, at: 100 * second))
        XCTAssertFalse(rest.isResting)
        XCTAssertFalse(rest.allow(true, at: 100 * second))
        XCTAssertFalse(rest.rests(at: 114 * second))
        XCTAssertTrue(rest.rests(at: 115 * second))
    }
}

/// An output started after a rest, on a device that may never come back.
final class OutputWakeTests: XCTestCase {
    private let second: UInt64 = 1_000_000_000

    func testOneThatAsksIsAlive() {
        var wake = OutputWake()
        XCTAssertFalse(wake.failed(asked: false, at: 100 * second), "it was never started")
        wake.started(asked: false, at: 100 * second)
        XCTAssertFalse(wake.failed(asked: false, at: 105 * second), "a slow speaker")
        XCTAssertFalse(wake.failed(asked: true, at: 107 * second))
        XCTAssertFalse(wake.failed(asked: false, at: 200 * second), "settled")
    }

    func testOneThatNeverAsksIsGivenUpOnce() {
        var wake = OutputWake()
        wake.started(asked: true, at: 100 * second)
        XCTAssertTrue(wake.failed(asked: false, at: 107 * second))
        XCTAssertFalse(wake.failed(asked: false, at: 120 * second))
    }

    /// A speaker slower than any known gets there: each new output is given
    /// twice the time, until one asks.
    func testEachOneGivenUpIsFollowedByMorePatience() {
        var wake = OutputWake()
        var now = 100 * second
        for patience: UInt64 in [6, 12, 24, 24] {
            wake.built(at: now)
            XCTAssertFalse(wake.failed(asked: false, at: now + (patience - 1) * second))
            now += (patience + 1) * second
            XCTAssertTrue(wake.failed(asked: false, at: now))
        }
        wake.built(at: now)
        XCTAssertFalse(wake.failed(asked: true, at: now + second))
        wake.built(at: now)
        XCTAssertTrue(wake.failed(asked: false, at: now + 7 * second))
    }

    /// Notification sounds, each over long before the time is up.
    func testShortSoundsAddUp() {
        var wake = OutputWake()
        wake.started(asked: true, at: 100 * second)
        XCTAssertFalse(wake.failed(asked: false, at: 101 * second))
        wake.started(asked: false, at: 160 * second)
        XCTAssertTrue(wake.failed(asked: false, at: 160 * second + 1))
        // One that did come to life in between starts the count again.
        wake.started(asked: true, at: 200 * second)
        wake.started(asked: true, at: 260 * second)
        XCTAssertFalse(wake.failed(asked: false, at: 261 * second))
    }
}
