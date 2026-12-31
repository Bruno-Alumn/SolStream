import XCTest
@testable import SolStreamClient

/// A window follows its app into full screen on the PC, and back out only
/// from a full screen it went into for the app.
final class FullScreenFollowTests: XCTestCase {
    private func follow(_ on: Bool, full: Bool, forHost: Bool) -> AppWindow.FullScreenFollow {
        AppWindow.followFullScreen(hostOn: on, isFullScreen: full, enteredForHost: forHost)
    }

    func testFollowsTheAppIn() {
        XCTAssertEqual(follow(true, full: false, forHost: false), .enter)
    }

    func testAlreadyFullScreenStays() {
        XCTAssertEqual(follow(true, full: true, forHost: false), .stay)
        XCTAssertEqual(follow(true, full: true, forHost: true), .stay)
    }

    func testFollowsTheAppOutOfAFullScreenItCausedOnly() {
        XCTAssertEqual(follow(false, full: true, forHost: true), .leave)
        // The user put it there: it stays.
        XCTAssertEqual(follow(false, full: true, forHost: false), .stay)
        XCTAssertEqual(follow(false, full: false, forHost: false), .stay)
    }

    func testWaitsOutAnAnimation() {
        XCTAssertEqual(AppWindow.followFullScreen(hostOn: false, isFullScreen: true,
                                                  enteredForHost: true, transitioning: true), .wait)
        XCTAssertEqual(AppWindow.followFullScreen(hostOn: true, isFullScreen: false,
                                                  enteredForHost: false, transitioning: true), .wait)
    }

    /// In full screen by the person's choice as the app goes full screen too:
    /// nothing moves, but the app reaches the edges, and the pointer may.
    func testAnAppFullScreenInAFullScreenWindowReachesItsEdges() throws {
        final class FullScreen: NSWindow {
            override var styleMask: NSWindow.StyleMask {
                get { super.styleMask.union(.fullScreen) }
                set { super.styleMask = newValue }
            }
        }
        let window = AppWindow.unshown()
        let mac = try XCTUnwrap(window.window)
        let kind: AnyClass = try XCTUnwrap(object_getClass(mac))
        let capture = try XCTUnwrap(window.inputCapture)
        capture.edgeGuard = 8
        // Not in full screen, and out of it already: nothing to do.
        window.hostFullScreenChanged(false)
        XCTAssertEqual(capture.edgeGuard, 8)
        object_setClass(mac, FullScreen.self)
        window.hostFullScreenChanged(true)
        XCTAssertEqual(capture.edgeGuard, 0)
        XCTAssertFalse(window.followsFullScreenApp, "the person's full screen, not the app's")
        object_setClass(mac, kind)
        window.close()
    }

    // MARK: - A window held at one size

    /// A window built as a stream window is and held as `applySizeLimits`
    /// holds one whose app cannot be resized. Never shown.
    private func pinnedWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        let fixed = NSSize(width: 640, height: 360)
        window.contentMinSize = fixed
        window.contentMaxSize = fixed
        window.styleMask.remove(.resizable)
        return window
    }

    /// Held, AppKit takes the window into full screen no bigger than it is:
    /// the small picture in a black Space. Let go, it may fill the display.
    func testAHeldWindowIsLetGrowToFollowTheApp() {
        let window = pinnedWindow()
        XCTAssertLessThan(window.maxFullScreenContentSize.width, 700,
                          "AppKit no longer limits a held window in full screen")

        XCTAssertTrue(AppWindow.liftPin(on: window))
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertGreaterThan(window.maxFullScreenContentSize.width, 10_000)
        XCTAssertGreaterThan(window.maxFullScreenContentSize.height, 10_000)
        XCTAssertEqual(window.contentMinSize, NSSize(width: 640, height: 360),
                       "never smaller than the app is")
    }

    /// A window that can be resized has limits of its own -- the app's
    /// maximum, its room beside a neighbour -- and they are not a hold.
    func testAResizableWindowKeepsItsLimits() {
        let window = pinnedWindow()
        window.styleMask.insert(.resizable)
        window.contentMaxSize = NSSize(width: 900, height: 700)
        XCTAssertFalse(AppWindow.liftPin(on: window))
        XCTAssertEqual(window.contentMaxSize, NSSize(width: 900, height: 700))
    }
}
