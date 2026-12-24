import XCTest
@testable import AgentChannel
@testable import SolStreamClient

/// A streamed window minimised or hidden on the PC is said to be, and only
/// while it is.
final class OffScreenWatchTests: XCTestCase {
    private func status(minimised: Bool = false, visible: Bool = true) -> RemoteWindowStatus {
        AgentConnection.windowStatus(
            from: ["alive": true, "minimized": minimised, "visible": visible], alive: true)
    }

    func testMinimisedIsSaidOnTheSecondReplyAndTakenBackOnTheFirst() {
        var watch = OffScreenWatch()
        XCTAssertFalse(watch.take(status(), placed: true))
        XCTAssertNil(watch.said)
        XCTAssertTrue(watch.take(status(minimised: true), placed: true), "asks again soon")
        XCTAssertNil(watch.said, "one reply may be a passing moment")
        XCTAssertTrue(watch.take(status(minimised: true), placed: true),
                      "and goes on, to see it come back")
        XCTAssertEqual(watch.said, .minimised)
        XCTAssertFalse(watch.take(status(), placed: true))
        XCTAssertNil(watch.said)
    }

    func testAPassingMomentIsNeverSaid() {
        var watch = OffScreenWatch()
        for _ in 0..<3 {
            _ = watch.take(status(visible: false), placed: true)
            XCTAssertNil(watch.said)
            _ = watch.take(status(), placed: true)
            XCTAssertNil(watch.said)
        }
    }

    /// Opened from a launcher while minimised: the first `place` restores it.
    func testNothingIsSaidBeforeTheWindowIsPlaced() {
        var watch = OffScreenWatch()
        for _ in 0..<3 {
            XCTAssertFalse(watch.take(status(minimised: true), placed: false))
            XCTAssertNil(watch.said)
        }
        _ = watch.take(status(minimised: true), placed: true)
        XCTAssertNil(watch.said, "what came before does not count towards it")
    }

    /// Minimised to the notification area is both, and there is no taskbar
    /// button to look for.
    func testHiddenIsSaidOfAWindowThatIsBoth() {
        var watch = OffScreenWatch()
        _ = watch.take(status(minimised: true), placed: true)
        _ = watch.take(status(minimised: true), placed: true)
        XCTAssertEqual(watch.said, .minimised)
        _ = watch.take(status(minimised: true, visible: false), placed: true)
        _ = watch.take(status(minimised: true, visible: false), placed: true)
        XCTAssertEqual(watch.said, .hidden)
    }

    /// A host from before either field says nothing of the kind.
    func testAnOldHostsReplyIsOnTheScreen() {
        var watch = OffScreenWatch()
        let old = AgentConnection.windowStatus(from: ["alive": true], alive: true)
        XCTAssertFalse(watch.take(old, placed: true))
        XCTAssertFalse(watch.take(old, placed: true))
        XCTAssertNil(watch.said)
    }
}
