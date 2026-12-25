import XCTest
@testable import SolStreamClient

/// The display stays on while a stream is open, and only then.
final class StayAwakeTests: XCTestCase {
    func testHeldOnceAndReleasedOnce() {
        var begun = 0, ended = 0
        let awake = StayAwake(begin: { _ in begun += 1; return NSObject() },
                              end: { _ in ended += 1 })
        awake.hold()
        awake.hold()   // Switch App over a stream already held
        XCTAssertTrue(awake.isHeld)
        XCTAssertEqual(begun, 1)
        awake.release()
        awake.release()
        XCTAssertFalse(awake.isHeld)
        XCTAssertEqual(ended, 1)
    }

    func testLetGoWhenItGoes() {
        var ended = 0
        var awake: StayAwake? = StayAwake(begin: { _ in NSObject() }, end: { _ in ended += 1 })
        awake?.hold()
        awake = nil
        XCTAssertEqual(ended, 1)
    }

    /// A clock the tests turn by hand: what was asked to run later, and
    /// whether it was called off.
    private final class Later {
        private(set) var delays: [TimeInterval] = []
        private var blocks: [Int: () -> Void] = [:]
        var waiting: Int { blocks.count }

        func schedule(_ delay: TimeInterval, _ block: @escaping () -> Void) -> () -> Void {
            let id = delays.count
            delays.append(delay)
            blocks[id] = block
            return { [weak self] in self?.blocks[id] = nil }
        }

        func fire() {
            let due = blocks
            blocks = [:]
            due.values.forEach { $0() }
        }
    }

    private func make(_ later: Later) -> (StayAwake, begun: () -> Int, ended: () -> Int) {
        var begun = 0, ended = 0
        let awake = StayAwake(begin: { _ in begun += 1; return NSObject() },
                              end: { _ in ended += 1 },
                              after: later.schedule)
        return (awake, { begun }, { ended })
    }

    /// The PC went with nobody at the Mac: "Reconnecting…" stays up for as
    /// long as it is off, and used to keep the display on for as long too.
    func testAPictureGoneForLongLetsGo() {
        let later = Later()
        let (awake, _, ended) = make(later)
        awake.hold()
        awake.pictureLost()
        XCTAssertTrue(awake.isHeld, "not at once: a short outage in a film")
        XCTAssertEqual(later.delays, [StayAwake.grace])
        later.fire()
        XCTAssertFalse(awake.isHeld)
        XCTAssertEqual(ended(), 1)
    }

    /// The watchdog says "stalled" again every second; counted from each,
    /// the time would never be up.
    func testCountedFromTheFirstReportNotTheLast() {
        let later = Later()
        let (awake, _, _) = make(later)
        awake.hold()
        awake.pictureLost()
        awake.pictureLost()
        awake.pictureLost()
        XCTAssertEqual(later.delays.count, 1)
        later.fire()
        XCTAssertFalse(awake.isHeld)
        // Let go already: nothing more to wait for.
        awake.pictureLost()
        XCTAssertEqual(later.delays.count, 1)
    }

    func testAShortLossNeverLetsGo() {
        let later = Later()
        let (awake, begun, ended) = make(later)
        awake.hold()
        awake.pictureLost()
        awake.pictureBack()
        XCTAssertEqual(later.waiting, 0, "called off")
        later.fire()
        XCTAssertTrue(awake.isHeld)
        XCTAssertEqual(begun(), 1)
        XCTAssertEqual(ended(), 0)
        // And the next loss is counted afresh.
        awake.pictureLost()
        XCTAssertEqual(later.delays.count, 2)
    }

    /// After it let go, or after an error card released it, the picture
    /// coming back holds again: a fresh session's first frame is all the
    /// stream says.
    func testThePictureBackHoldsAgain() {
        let later = Later()
        let (awake, begun, _) = make(later)
        awake.hold()
        awake.pictureLost()
        later.fire()
        XCTAssertFalse(awake.isHeld)
        awake.pictureBack()
        XCTAssertTrue(awake.isHeld)
        XCTAssertEqual(begun(), 2)

        awake.release()   // "Lost the stream"
        awake.pictureBack()
        XCTAssertTrue(awake.isHeld)
        XCTAssertEqual(begun(), 3)
    }

    /// The stream ended, or its window closed, while the picture was away:
    /// the count goes with it, and cannot let go of the next stream's hold.
    func testAReleaseCallsOffTheCount() {
        let later = Later()
        let (awake, _, ended) = make(later)
        awake.hold()
        awake.pictureLost()
        awake.release()
        XCTAssertEqual(later.waiting, 0)
        awake.hold()   // the next stream
        later.fire()
        XCTAssertTrue(awake.isHeld)
        XCTAssertEqual(ended(), 1)
    }

    /// Every stream window minimised, covered or on another Space: nobody is
    /// watching, pictures or not.
    func testAStreamNobodyCanSeeLetsGo() {
        let later = Later()
        let (awake, begun, ended) = make(later)
        awake.hold()
        awake.seen(false)
        awake.pictureBack()
        XCTAssertEqual(later.delays, [StayAwake.grace])
        later.fire()
        XCTAssertFalse(awake.isHeld)
        XCTAssertEqual(ended(), 1)
        awake.pictureBack()
        XCTAssertFalse(awake.isHeld, "pictures held the display with every window hidden")
        awake.seen(true)
        XCTAssertTrue(awake.isHeld)
        XCTAssertEqual(begun(), 2)
    }

    /// Over to another Space and back again.
    func testAShortLookElsewhereChangesNothing() {
        let later = Later()
        let (awake, begun, ended) = make(later)
        awake.hold()
        awake.seen(false)
        awake.seen(true)
        XCTAssertEqual(later.waiting, 0)
        XCTAssertEqual(begun(), 1)
        XCTAssertEqual(ended(), 0)
    }

    /// Seen again, over a picture that has not come back: still nothing to
    /// stay on for. And a stream that is over is not held by its windows.
    func testAWindowWithNoPictureHoldsNothing() {
        let later = Later()
        let (awake, _, _) = make(later)
        awake.hold()
        awake.pictureLost()
        awake.seen(false)
        awake.seen(true)
        later.fire()
        XCTAssertFalse(awake.isHeld)
        awake.seen(true)
        XCTAssertFalse(awake.isHeld)
        awake.hold()
        awake.release()
        awake.seen(true)
        XCTAssertFalse(awake.isHeld)
        // The next stream opens in a window of its own.
        awake.seen(false)
        awake.hold()
        XCTAssertTrue(awake.isHeld)
    }

    /// The sound output rests only while nothing holds the Mac awake.
    func testItSaysWhenTheHoldChanges() {
        let later = Later()
        let (awake, _, _) = make(later)
        var told: [Bool] = []
        awake.onChange = { told.append($0) }
        awake.hold()
        awake.hold()
        awake.seen(false)
        later.fire()
        awake.release()
        awake.seen(true)
        awake.pictureBack()
        XCTAssertEqual(told, [true, false, true])
    }

    /// Files both ways at once: held until the last of them is across.
    func testFilesCrossingKeepTheMacFromSleeping() {
        var begun = 0, ended = 0
        let hold = TransferHold(begin: { begun += 1; return NSObject() }, end: { _ in ended += 1 })
        hold.set(true, for: "sending")
        hold.set(true, for: "sending")
        hold.set(true, for: "receiving")
        hold.set(false, for: "sending")
        XCTAssertTrue(hold.isHeld)
        hold.set(false, for: "receiving")
        hold.set(false, for: "receiving")
        XCTAssertFalse(hold.isHeld)
        XCTAssertEqual(begun, 1)
        XCTAssertEqual(ended, 1)
    }
}
