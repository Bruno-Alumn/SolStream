import XCTest
@testable import AudioRenderer

/// The sound output rests when there is nothing to play, and never while
/// there is.
final class OutputRestTests: XCTestCase {
    private let second: UInt64 = 1_000_000_000

    func testItRestsAfterALongSilenceAndNotBefore() {
        var rest = OutputRest(startedAt: 100 * second)
        XCTAssertFalse(rest.rests(at: 114 * second))
        XCTAssertTrue(rest.rests(at: 115 * second))
        XCTAssertTrue(rest.isResting)
        XCTAssertFalse(rest.rests(at: 120 * second), "stopped twice")
    }

    /// Packets of silence, as one app's sound sends between sounds, do not
    /// keep it going, and are not queued up while it rests.
    func testSilenceArrivingIsStillSilence() {
        var rest = OutputRest(startedAt: 0)
        for time in 1...14 {
            XCTAssertEqual(rest.packet(isSound: false, at: UInt64(time) * second), .play)
        }
        XCTAssertTrue(rest.rests(at: 15 * second))
        XCTAssertEqual(rest.packet(isSound: false, at: 16 * second), .drop)
    }

    func testTheFirstSoundWakesItOnce() {
        var rest = OutputRest(startedAt: 0)
        XCTAssertTrue(rest.rests(at: 20 * second))
        XCTAssertEqual(rest.packet(isSound: true, at: 30 * second), .wake)
        XCTAssertEqual(rest.packet(isSound: true, at: 30 * second), .play)
        XCTAssertFalse(rest.isResting)
        XCTAssertFalse(rest.rests(at: 44 * second), "counted from before the sound")
        XCTAssertTrue(rest.rests(at: 45 * second))
    }

    func testSoundKeepsItGoing() {
        var rest = OutputRest(startedAt: 0)
        for time in stride(from: UInt64(5), to: 100, by: 10) {
            XCTAssertEqual(rest.packet(isSound: true, at: time * second), .play)
            XCTAssertFalse(rest.rests(at: (time + 9) * second))
        }
    }

    /// The clock read on another thread a moment earlier than the last sound.
    func testAClockABitBehindIsNoLongSilence() {
        var rest = OutputRest(startedAt: 0)
        _ = rest.packet(isSound: true, at: 50 * second)
        XCTAssertFalse(rest.rests(at: 49 * second))
    }
}
