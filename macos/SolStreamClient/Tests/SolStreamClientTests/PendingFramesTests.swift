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
        for i in 0..<PendingFrames.maxBacklog {
            XCTAssertEqual(pending.push(frame(UInt8(i)), isIdr: false, now: Double(i) / 60), .queued)
        }
        XCTAssertEqual(pending.push(frame(99), isIdr: false, now: 8.0 / 60), .droppedBacklog)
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
        for _ in 0..<13 { _ = pending.takeNext() }
        // Seven left, and the stream goes on: what is oldest counts.
        XCTAssertEqual(pending.push(frame(20), isIdr: false, now: 5.09), .queued)
        XCTAssertEqual(pending.push(frame(21), isIdr: false, now: 5.09), .queued)
        XCTAssertEqual(pending.push(frame(22), isIdr: false, now: 5.11), .droppedBacklog)

        var flooded = PendingFrames()
        for i in 0..<PendingFrames.mostWaiting {
            XCTAssertEqual(flooded.push(frame(UInt8(i)), isIdr: false, now: 5), .queued)
        }
        XCTAssertEqual(flooded.push(frame(99), isIdr: false, now: 5), .droppedBacklog)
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
