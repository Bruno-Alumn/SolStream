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

    /// The monitor beside it was switched off: the same display, in the corner.
    func testADisplayThatOnlyMovedIsFollowed() {
        func listed(x: Int = 0, width: Int = 3600, name: String = #"\\.\DISPLAY13"#,
                    adapter: String = "Virtual Display Driver") -> RemoteDisplay {
            RemoteDisplay(name: name, adapter: adapter, x: x, y: 0, width: width, height: 2338,
                          isPrimary: true, isCaptured: true)
        }
        XCTAssertEqual(AppDelegate.sameElsewhere(virtual, in: [listed()]), listed())
        XCTAssertNil(AppDelegate.sameElsewhere(virtual, in: [virtual]), "it has not moved")
        XCTAssertNil(AppDelegate.sameElsewhere(virtual, in: []), "no list says nothing")
        XCTAssertNil(AppDelegate.sameElsewhere(virtual, in: [listed(width: 1920)]), "another size")
        XCTAssertNil(AppDelegate.sameElsewhere(virtual, in: [listed(name: "other")]))
        XCTAssertNil(AppDelegate.sameElsewhere(virtual, in: [listed(adapter: "NVIDIA")]))
        // A name a real monitor had can be another monitor's now, which
        // nobody agreed to show.
        let real = listed(x: 3440, adapter: "NVIDIA")
        XCTAssertNil(AppDelegate.sameElsewhere(real, in: [listed(adapter: "NVIDIA")]))
    }

    /// What a window holds of the PC's desktop goes along.
    func testAWindowGoesWithItsDisplay() {
        let app = AppWindow.unshown()
        let before = app.tile
        let room = app.room
        let shown = app.shownPicture
        app.displayMoved(to: RemoteDisplay(name: "D", adapter: "Virtual Display Driver",
                                           x: -3600, y: 200, width: 3600, height: 2338,
                                           isPrimary: false, isCaptured: true))
        XCTAssertEqual(app.tile, before.offsetBy(dx: -3600, dy: 200))
        XCTAssertEqual(app.occupied.origin, CGPoint(x: -3600, y: 200))
        XCTAssertEqual(app.room, room.offsetBy(dx: -3600, dy: 200))
        XCTAssertEqual(app.shownPicture, shown.offsetBy(dx: -3600, dy: 200))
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
