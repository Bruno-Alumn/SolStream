import XCTest
@testable import SolStreamClient

/// The frames waiting for the decoder: in order, an IDR replacing what
/// waits, and a backlog dropped whole until the next IDR.
final class PendingFramesTests: XCTestCase {
    private func frame(_ byte: UInt8) -> Data { Data([byte]) }

    func testFramesWaitInOrder() {
        var pending = PendingFrames()
        XCTAssertEqual(pending.push(frame(1), isIdr: true), .queued)
        XCTAssertEqual(pending.push(frame(2), isIdr: false), .queued)
        XCTAssertEqual(pending.push(frame(3), isIdr: false), .queued)
        XCTAssertEqual(pending.takeAll().map { $0.data }, [frame(1), frame(2), frame(3)])
        XCTAssertFalse(pending.hasFrames)
    }

    func testAnIdrReplacesWhatWaits() {
        var pending = PendingFrames()
        _ = pending.push(frame(1), isIdr: false)
        _ = pending.push(frame(2), isIdr: false)
        XCTAssertEqual(pending.push(frame(3), isIdr: true), .queued)
        let taken = pending.takeAll()
        XCTAssertEqual(taken.map { $0.data }, [frame(3)])
        XCTAssertEqual(taken.map { $0.isIdr }, [true])
    }

    func testABacklogIsDroppedUntilTheNextIdr() {
        var pending = PendingFrames()
        for i in 0..<30 {
            XCTAssertEqual(pending.push(frame(UInt8(i)), isIdr: false, now: Double(i) / 60), .queued)
        }
        XCTAssertEqual(pending.push(frame(99), isIdr: false, now: 30.1 / 60), .droppedBacklog)
        XCTAssertEqual(pending.lastDropped.frames, 30)
        XCTAssertEqual(pending.lastDropped.waited, 30.1 / 60, accuracy: 0.001)
        XCTAssertFalse(pending.hasFrames)
        // Nothing built on what was dropped gets through...
        XCTAssertEqual(pending.push(frame(100), isIdr: false), .droppedFrame)
        XCTAssertFalse(pending.hasFrames)
        // ...until an IDR.
        XCTAssertEqual(pending.push(frame(101), isIdr: true), .queued)
        XCTAssertEqual(pending.push(frame(102), isIdr: false), .queued)
        XCTAssertEqual(pending.takeAll().map { $0.data }, [frame(101), frame(102)])
    }

    /// A repaired picture lets go of all those that waited behind it at once.
    /// That is not a decoder that has stalled, until it is.
    func testPicturesLetGoTogetherAreNotABacklog() {
        var pending = PendingFrames()
        for i in 0..<20 {
            XCTAssertEqual(pending.push(frame(UInt8(i)), isIdr: false, now: 5), .queued)
        }
        for _ in 0..<13 { _ = pending.takeNext(now: 5.05) }
        // Seven left, and the stream goes on: what is oldest counts.
        XCTAssertEqual(pending.push(frame(20), isIdr: false, now: 5.49), .queued)
        XCTAssertEqual(pending.push(frame(21), isIdr: false, now: 5.49), .queued)
        XCTAssertEqual(pending.push(frame(22), isIdr: false, now: 5.51), .droppedBacklog)

        var flooded = PendingFrames()
        for i in 0..<PendingFrames.mostWaiting {
            XCTAssertEqual(flooded.push(frame(UInt8(i)), isIdr: false, now: 5), .queued)
        }
        XCTAssertEqual(flooded.push(frame(99), isIdr: false, now: 5), .droppedBacklog)
    }

    /// A 60 fps stream into a decoder that takes `perFrame` for a picture and
    /// does nothing at all until `stall`. Returns when the backlog was first
    /// dropped, and how late the last picture came out.
    private func stream(seconds: Double, stall: Double, perFrame: Double)
        -> (droppedAt: Double?, lastWait: Double, pending: PendingFrames) {
        var pending = PendingFrames()
        var arrived: [Double] = [], free = stall, lastWait = 0.0
        for i in 0..<Int(seconds * 60) {
            let now = Double(i) / 60
            // Everything the decoder had time to take before this one came.
            while !arrived.isEmpty, max(free, arrived[0]) <= now {
                let start = max(free, arrived[0])
                XCTAssertNotNil(pending.takeNext(now: start))
                lastWait = start - arrived.removeFirst()
                free = start + perFrame
            }
            guard pending.push(frame(0), isIdr: i == 0, now: now) == .queued else {
                return (now, lastWait, pending)
            }
            arrived.append(now)
        }
        return (nil, lastWait, pending)
    }

    /// An M1 Max takes 4 ms for a 3600x2338 picture. Held up for a good part
    /// of a second it is soon level again, and no keyframe is needed.
    func testAStallIsCaughtUpWith() {
        for stall in [0.15, 0.3, 0.45] {
            let (droppedAt, lastWait, pending) = stream(seconds: 5, stall: stall, perFrame: 0.004)
            XCTAssertNil(droppedAt, "held up for \(stall) s")
            XCTAssertLessThan(lastWait, 0.001)
            XCTAssertEqual(pending.timesCaughtUp, 1)
            XCTAssertEqual(pending.longestWait, stall, accuracy: 0.02)
        }
    }

    func testADecoderThatHasStoppedIsNotWaitedFor() {
        let (droppedAt, _, pending) = stream(seconds: 5, stall: 60, perFrame: 0.004)
        XCTAssertEqual(droppedAt ?? 99, PendingFrames.hopelessAfter, accuracy: 0.02)
        XCTAssertEqual(pending.timesCaughtUp, 0)
    }

    /// A fifth slower than the stream: a little later with every picture, for
    /// ever. Given up on long before it is half a second late.
    func testADecoderTooSlowForTheStreamIsNotFollowedIntoThePast() {
        let (droppedAt, lastWait, _) = stream(seconds: 10, stall: 0, perFrame: 0.02)
        XCTAssertEqual(droppedAt ?? 99, 1.6, accuracy: 0.1)
        XCTAssertLessThan(lastWait, 0.3)
    }

    /// Few pictures, however late: a still screen's next one is not worth a
    /// keyframe.
    func testAFewLatePicturesAreKept() {
        var pending = PendingFrames()
        for i in 0..<PendingFrames.maxBacklog {
            XCTAssertEqual(pending.push(frame(UInt8(i)), isIdr: false, now: Double(i)), .queued)
        }
    }

    func testNothingAfterStop() {
        var pending = PendingFrames()
        _ = pending.push(frame(1), isIdr: true)
        pending.stop()
        XCTAssertFalse(pending.hasFrames)
        XCTAssertEqual(pending.push(frame(2), isIdr: true), .droppedFrame)
        XCTAssertFalse(pending.hasFrames)
    }

    /// One at a time, and whether an IDR still waits.
    func testTakenOneAtATimeAndAnIdrIsSeenWaiting() {
        var pending = PendingFrames()
        XCTAssertFalse(pending.idrWaiting)
        _ = pending.push(frame(1), isIdr: true)
        _ = pending.push(frame(2), isIdr: false)
        XCTAssertTrue(pending.idrWaiting)
        XCTAssertEqual(pending.takeNext()?.data, frame(1))
        XCTAssertFalse(pending.idrWaiting, "the IDR has gone to the decoder")
        XCTAssertEqual(pending.takeNext()?.data, frame(2))
        XCTAssertNil(pending.takeNext())
    }
}
