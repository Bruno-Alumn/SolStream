import AppKit
import XCTest
@testable import SolStreamClient

/// The app list and the connect window come back where they were put, and
/// never where they cannot be reached.
final class WindowPlaceTests: XCTestCase {
    private let main = NSRect(x: 0, y: 0, width: 1800, height: 1130)
    private let second = NSRect(x: 1800, y: 200, width: 1920, height: 1055)

    override func tearDown() {
        [WindowPlace.Slot.connect, .appList, .addApp].forEach(WindowPlace.forget)
        super.tearDown()
    }

    func testAPlaceOnADisplayIsReachable() {
        XCTAssertTrue(WindowPlace.reachable(NSPoint(x: 100, y: 900), width: 520, on: [main]))
        XCTAssertTrue(WindowPlace.reachable(NSPoint(x: 2500, y: 1000), width: 520, on: [main, second]))
        // Half off the side: still enough title bar to drag it back by.
        XCTAssertTrue(WindowPlace.reachable(NSPoint(x: 1500, y: 900), width: 520, on: [main]))
        XCTAssertTrue(WindowPlace.reachable(NSPoint(x: -300, y: 900), width: 520, on: [main]))
    }

    func testAPlaceOnADisplayThatHasGoneIsNot() {
        XCTAssertFalse(WindowPlace.reachable(NSPoint(x: 2500, y: 1000), width: 520, on: [main]))
        XCTAssertFalse(WindowPlace.reachable(NSPoint(x: 100, y: 900), width: 520, on: []))
        // A sliver at the edge, or the title bar above the top of the display.
        XCTAssertFalse(WindowPlace.reachable(NSPoint(x: 1750, y: 900), width: 520, on: [main]))
        XCTAssertFalse(WindowPlace.reachable(NSPoint(x: 100, y: 1150), width: 520, on: [main]))
        XCTAssertFalse(WindowPlace.reachable(NSPoint(x: 100, y: 10), width: 520, on: [main]))
    }

    private func window() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    /// A window that was never on screen was never put anywhere: nothing is
    /// kept from it, and the next one is centred as before.
    func testNothingIsKeptFromAWindowNeverShown() {
        let first = window()
        first.setFrameTopLeftPoint(NSPoint(x: 300, y: 800))
        WindowPlace.remember(first, as: .appList)
        XCTAssertFalse(WindowPlace.restore(window(), as: .appList, screens: [main]))
    }

    /// With nothing kept, and with the place gone, the caller centres.
    func testNothingKeptOrOutOfReachIsNotRestored() {
        let next = window()
        let before = next.frame
        XCTAssertFalse(WindowPlace.restore(next, as: .connect, screens: [main]))
        XCTAssertEqual(next.frame, before)
    }

    /// The next window in a slot opens with its corner where the last one's
    /// was, whatever its height; the other slots are not moved by it.
    func testTheNextWindowOpensWhereTheLastWasPut() {
        WindowPlace.keep(NSPoint(x: 2100, y: 900), as: .appList)
        let next = window()
        XCTAssertTrue(WindowPlace.restore(next, as: .appList, screens: [main, second]))
        XCTAssertEqual(next.frame.minX, 2100)
        XCTAssertEqual(next.frame.maxY, 900)

        let adding = window()
        XCTAssertFalse(WindowPlace.restore(adding, as: .addApp, screens: [main, second]))
        XCTAssertFalse(WindowPlace.restore(window(), as: .connect, screens: [main, second]))
    }

    /// The second display unplugged since: the window is not sent to where
    /// it was, and the caller centres it.
    func testAPlaceOnADisplayThatHasGoneIsNotRestored() {
        WindowPlace.keep(NSPoint(x: 2100, y: 900), as: .connect)
        let next = window()
        let before = next.frame
        XCTAssertFalse(WindowPlace.restore(next, as: .connect, screens: [main]))
        XCTAssertEqual(next.frame, before)
    }
}
