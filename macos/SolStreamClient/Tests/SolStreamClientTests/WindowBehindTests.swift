import AppKit
import XCTest
import SolStreamLogging
@testable import InputCapture
@testable import MediaSession

/// The mouse over a stream window that does not have the keyboard.
final class WindowBehindTests: XCTestCase {
    private var savedMode: Any?
    private var window: NSWindow!
    private var capture: InputCapture!
    private var packets: [[UInt8]] = []
    private var buttons = 0

    override func setUp() {
        super.setUp()
        savedMode = UserDefaults.solStream.object(forKey: "SolStream.pointerMode")
        InputCapture.pointerMode = .desktop
        _ = NSApplication.shared
        (window, capture) = makeWindow()
        packets = []
        buttons = 0
        capture.buttonsPressedNow = { [unowned self] in self.buttons }
        capture.onInput = { [unowned self] in self.packets.append([UInt8]($0)) }
    }

    override func tearDown() {
        capture.disableCapture()
        capture = nil
        window = nil
        if let savedMode {
            UserDefaults.solStream.set(savedMode, forKey: "SolStream.pointerMode")
        } else {
            UserDefaults.solStream.removeObject(forKey: "SolStream.pointerMode")
        }
        super.tearDown()
    }

    private func makeWindow() -> (NSWindow, InputCapture) {
        let size = NSSize(width: 400, height: 300)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let view = NSView(frame: NSRect(origin: .zero, size: size))
        window.contentView = view
        let capture = InputCapture()
        capture.lockSystemPointer = { _ in }
        capture.attach(to: view)
        capture.sourceRect = CGRect(x: 0, y: 0, width: 800, height: 600)
        capture.canvasSize = CGSize(width: 800, height: 600)
        return (window, capture)
    }

    /// One notch up, over a point of the picture. An event with no window
    /// gives its place on the screen, from the bottom.
    private func scroll(at point: NSPoint = NSPoint(x: 200, y: 150),
                        flags: CGEventFlags = []) throws -> NSEvent {
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                       wheel1: 1, wheel2: 0, wheel3: 0))
        let height = try XCTUnwrap(NSScreen.screens.first).frame.height
        cg.location = CGPoint(x: point.x, y: height - point.y)
        cg.flags = flags
        let event = try XCTUnwrap(NSEvent(cgEvent: cg))
        try XCTSkipUnless(event.window == nil && abs(event.locationInWindow.x - point.x) < 1
                          && abs(event.locationInWindow.y - point.y) < 1,
                          "this Mac puts a made scroll elsewhere")
        return event
    }

    private func press(_ type: NSEvent.EventType, age: TimeInterval = 0) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: NSPoint(x: 200, y: 150), modifierFlags: [],
                           timestamp: ProcessInfo.processInfo.systemUptime - age,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                           clickCount: 1, pressure: 1)!
    }

    private var kinds: [UInt8] { packets.map { $0[0] } }
    private let position = SMTInput.Kind.mouseAbs.rawValue
    private let wheel = SMTInput.Kind.scrollV.rawValue

    // MARK: - Scrolling

    func testAScrollGoesToTheWindowUnderThePointer() throws {
        capture.handleViewScroll(try scroll())
        XCTAssertEqual(kinds, [position, wheel])
        XCTAssertEqual(Array(packets[1][2...]), [0, 120])
    }

    /// The monitor sends those of the window with the keyboard; the view is
    /// handed the same event after it.
    func testAScrollIsNotSentTwice() throws {
        capture.enableCapture()
        packets = []
        capture.handleViewScroll(try scroll())
        XCTAssertEqual(packets, [])
    }

    func testWhatIsNotAPlainScrollOfThisWindowIsNotSent() throws {
        for flags in [CGEventFlags.maskControl, .maskAlternate, .maskCommand] {
            capture.handleViewScroll(try scroll(flags: flags))
        }
        XCTAssertEqual(packets, [], "a modified scroll went, without its modifier")
        buttons = 1
        capture.handleViewScroll(try scroll())
        XCTAssertEqual(packets, [], "a scroll moved the PC's pointer in the middle of a drag")
        buttons = 0
        capture.handleViewScroll(try scroll(at: NSPoint(x: 390, y: 700)))
        XCTAssertEqual(packets, [], "a scroll outside the picture went")
        capture.isOverOwnUI = { _ in true }
        capture.handleViewScroll(try scroll())
        XCTAssertEqual(packets, [], "a scroll over the status card went")
        capture.isOverOwnUI = nil
        capture.acceptsInput = { false }
        capture.handleViewScroll(try scroll())
        XCTAssertEqual(packets, [], "a scroll went to a session that is not running")
    }

    /// A game in another window has the mouse; its pointer is not there to be
    /// moved.
    func testNoScrollWhileAGameHasTheMouse() throws {
        InputCapture.pointerMode = .gaming
        let (gameWindow, game) = makeWindow()
        game.pointerStandIn = { CGPoint(x: 0.5, y: 0.5) }
        game.buttonsPressedNow = { 0 }
        game.enableCapture()
        game.hostCursorVisibilityChanged(hidden: false)
        game.hostCursorVisibilityChanged(hidden: true)
        XCTAssertTrue(game.isPointerCaptured)
        capture.handleViewScroll(try scroll())
        XCTAssertEqual(packets, [])
        game.disableCapture()
        capture.handleViewScroll(try scroll())
        XCTAssertEqual(kinds, [position, wheel])

        // Let go of with ⌃⌥ and still reading the mouse's motion, in this
        // window: the pointer's move would turn the player round.
        packets = []
        capture.hostCursorVisibilityChanged(hidden: false)
        capture.hostCursorVisibilityChanged(hidden: true)
        capture.handleViewScroll(try scroll())
        XCTAssertEqual(packets, [])

        // Nor over a dialog of it, whose capture only its owner can tell.
        capture.hostCursorVisibilityChanged(hidden: false)
        capture.ownerReadsMotion = { true }
        capture.handleViewScroll(try scroll())
        XCTAssertEqual(packets, [])
        withExtendedLifetime(gameWindow) {}
    }

    // MARK: - The right button

    /// What `AppWindow` does as its window becomes key.
    private func becomeKey() {
        capture.enableCapture()
        packets = []
        let request = capture.focusRequested()
        XCTAssertEqual(packets, [], "the click went before the PC had focused its window")
        capture.focusSettled(request)
    }

    func testARightClickBringsTheWindowForwardAndIsMade() {
        var asked = 0
        capture.bringForward = { [unowned self] in asked += 1; self.buttons = 2; self.becomeKey() }
        capture.handleViewPress(press(.rightMouseDown))
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(kinds, [position, SMTInput.Kind.button.rawValue])
        XCTAssertEqual(Array(packets[1][2...]), [3, 1])
    }

    /// Another app was in front, and this one is given the keyboard only once
    /// the click is over: pressed and let go of together, not left held.
    func testAClickOverBeforeTheWindowIsKeyIsWhole() {
        capture.bringForward = {}
        capture.handleViewPress(press(.rightMouseDown))
        XCTAssertEqual(packets, [])
        becomeKey()
        XCTAssertEqual(packets.filter { $0[0] == SMTInput.Kind.button.rawValue }.map { Array($0[2...]) },
                       [[3, 1], [3, 0]])
    }

    /// A window that took its time, or never came: no click out of nowhere.
    func testAnOldPressIsForgotten() {
        capture.bringForward = {}
        capture.handleViewPress(press(.rightMouseDown, age: 5))
        becomeKey()
        XCTAssertEqual(packets, [])
    }

    /// Not brought forward by the right button, and then by the left: the
    /// left one's click alone, and nothing left down under it.
    func testALeftClickAfterItIsTheOneMeant() {
        capture.bringForward = {}
        capture.handleViewPress(press(.rightMouseDown))
        buttons = 1
        becomeKey()
        XCTAssertEqual(packets, [])
    }

    /// The left button is AppKit's: it makes the window key by itself, and
    /// the press is handed over after.
    func testALeftPressAsksForNothing() {
        capture.bringForward = { XCTFail("asked for the keyboard") }
        capture.handleViewPress(press(.leftMouseDown))
        XCTAssertEqual(packets, [])
    }

    // MARK: - Swipes

    /// To the right is back, as in Finder and Safari.
    func testASwipeIsAThumbButton() {
        XCTAssertEqual(InputCapture.button(forSwipe: 1), .extra1)
        XCTAssertEqual(InputCapture.button(forSwipe: -1), .extra2)
        XCTAssertNil(InputCapture.button(forSwipe: 0), "a swipe up or down is no button")
    }
}
