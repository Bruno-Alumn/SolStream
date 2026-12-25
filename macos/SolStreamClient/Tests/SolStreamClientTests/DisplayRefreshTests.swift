import CoreGraphics
import XCTest
@testable import AgentChannel
@testable import SolStreamClient

/// What opening an app does with the PC's answer to "which displays".
final class DisplayRefreshTests: XCTestCase {
    private let virtual = RemoteDisplay(name: #"\\.\DISPLAY13"#, adapter: "Virtual Display Driver",
                                        x: 3440, y: 0, width: 3600, height: 2338,
                                        isPrimary: false, isCaptured: true)

    func testNoAnswerFallsBackOnTheListHeld() {
        XCTAssertEqual(AppDelegate.displaysToUse(answer: nil, held: [virtual]), [virtual],
                       "a request that failed, or a reply with no list, is no answer")
    }

    /// The PC says its displays changed: the stream ends only for its own.
    func testOnlyTheStreamsOwnDisplayMovingCounts() {
        let monitor = RemoteDisplay(name: #"\\.\DISPLAY1"#, adapter: "NVIDIA GeForce RTX 4070",
                                    x: 0, y: 0, width: 3440, height: 1440,
                                    isPrimary: true, isCaptured: false)
        XCTAssertFalse(AppDelegate.hasMoved(virtual, in: [monitor, virtual]))
        XCTAssertFalse(AppDelegate.hasMoved(virtual, in: [monitor.resized(width: 2560, height: 1440),
                                                          virtual]))
        // The monitor was switched off, and the display went to the corner.
        let moved = RemoteDisplay(name: virtual.name, adapter: virtual.adapter, x: 0, y: 0,
                                  width: 3600, height: 2338, isPrimary: true, isCaptured: true)
        XCTAssertTrue(AppDelegate.hasMoved(virtual, in: [moved]))
        XCTAssertTrue(AppDelegate.hasMoved(virtual, in: [monitor, virtual.resized(width: 1920,
                                                                                  height: 1080)]))
        XCTAssertTrue(AppDelegate.hasMoved(virtual, in: [monitor]), "it is gone")
        XCTAssertFalse(AppDelegate.hasMoved(virtual, in: []), "no list says nothing")
    }

    func testAnEmptyAnswerIsAnAnswer() {
        XCTAssertEqual(AppDelegate.displaysToUse(answer: [], held: [virtual]), [],
                       "a PC with no display says so, rather than streaming one that has gone")
    }

    func testAResizedDisplayIsTakenAsThePCListsIt() {
        let listed = virtual.resized(width: 3024, height: 1964)
        XCTAssertEqual(AppDelegate.resizedCapture(virtual, listed: [listed],
                                                  achieved: CGSize(width: 1, height: 1)), listed)
    }

    func testWithNoListingTheCanvasReplysSizeIsUsed() {
        let updated = AppDelegate.resizedCapture(virtual, listed: nil,
                                                 achieved: CGSize(width: 3024, height: 1964))
        XCTAssertEqual(updated.width, 3024)
        XCTAssertEqual(updated.height, 1964, "never the old size, which every crop would use")
        XCTAssertEqual(updated.name, virtual.name)
        let notListed = AppDelegate.resizedCapture(virtual, listed: [],
                                                   achieved: CGSize(width: 3024, height: 1964))
        XCTAssertEqual(notListed.width, 3024)
    }
}
