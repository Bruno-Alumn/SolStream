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

/// Where each streamed app's window goes back to.
final class StreamPlacesTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "SolStream.StreamPlacesTests"
    private let main = NSRect(x: 0, y: 0, width: 1800, height: 1130)
    private let second = NSRect(x: 1800, y: 200, width: 1920, height: 1055)
    private let chrome = CGSize(width: 0, height: 32)

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func place(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat = 900,
                       _ height: CGFloat = 600) -> StreamPlaces.Place {
        .init(corner: CGPoint(x: x, y: y), size: CGSize(width: width, height: height))
    }

    func testEachAppOnEachPCHasItsOwn() {
        let notes = StreamPlaces.key(for: AppLink(host: "studio", name: "Notes", path: "C:\\Notes.lnk"))
        let other = StreamPlaces.key(for: AppLink(host: "laptop", name: "Notes", path: "C:\\Notes.lnk"))
        XCTAssertEqual(notes, StreamPlaces.key(for: AppLink(host: "studio", name: "Renamed",
                                                            path: "c:\\notes.LNK")))
        StreamPlaces.keep(place(10, 900), for: notes, in: defaults)
        XCTAssertNil(StreamPlaces.place(for: other, in: defaults))
        StreamPlaces.keep(place(20, 900), for: other, in: defaults)
        StreamPlaces.keep(place(30, 900), for: notes, in: defaults)
        XCTAssertEqual(StreamPlaces.place(for: notes, in: defaults), place(30, 900))
        StreamPlaces.forget(host: "studio", in: defaults)
        XCTAssertNil(StreamPlaces.place(for: notes, in: defaults))
        XCTAssertEqual(StreamPlaces.place(for: other, in: defaults), place(20, 900))
        StreamPlaces.forget(in: defaults)
        XCTAssertNil(StreamPlaces.place(for: other, in: defaults))
    }

    func testTheOldestIsForgottenFirst() {
        for index in 0...StreamPlaces.limit {
            StreamPlaces.keep(place(CGFloat(index), 900), for: "app\(index)", in: defaults)
        }
        XCTAssertNil(StreamPlaces.place(for: "app0", in: defaults))
        XCTAssertNotNil(StreamPlaces.place(for: "app1", in: defaults))
        XCTAssertNotNil(StreamPlaces.place(for: "app\(StreamPlaces.limit)", in: defaults))
    }

    func testItOpensWhereItWasIfThatDisplayIsThere() {
        let kept = place(2100, 1100)
        XCTAssertEqual(StreamPlaces.opening(kept, chrome: chrome, others: [],
                                            screens: [main, second]), kept)
        XCTAssertNil(StreamPlaces.opening(kept, chrome: chrome, others: [], screens: [main]))
        XCTAssertNil(StreamPlaces.opening(place(100, 900, 0, 0), chrome: chrome, others: [],
                                          screens: [main]))
    }

    /// Kept on a bigger display than the one there now.
    func testItIsNoBiggerThanItsDisplay() {
        let opening = StreamPlaces.opening(place(100, 1100, 2400, 1400), chrome: chrome, others: [],
                                           screens: [main])
        XCTAssertEqual(opening?.size, CGSize(width: 1800, height: 1098))
    }

    /// Two windows of one app, both going back to one place.
    func testItStepsOffAWindowAlreadyThere() {
        let kept = place(100, 900)
        let opening = StreamPlaces.opening(kept, chrome: chrome,
                                           others: [CGPoint(x: 100, y: 900), CGPoint(x: 122, y: 878)],
                                           screens: [main])
        XCTAssertEqual(opening?.corner, CGPoint(x: 144, y: 856))
        XCTAssertEqual(StreamPlaces.opening(kept, chrome: chrome, others: [CGPoint(x: 400, y: 900)],
                                            screens: [main]), kept)
    }
}

/// Quitting with files on their way to the PC.
final class SendingQuitTests: XCTestCase {
    /// Return keeps sending; the way out is the other button.
    func testTheQuestionDefaultsToKeepSending() {
        let alert = AppWindow.sendingAlert(verb: "Quit", pc: "STUDIO")
        XCTAssertEqual(alert.messageText, "Files are still being sent to STUDIO")
        XCTAssertEqual(alert.buttons.map(\.title), ["Keep Sending", "Quit"])
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r")
        XCTAssertEqual(AppWindow.sendingAlert(verb: "Close", pc: "").messageText,
                       "Files are still being sent to the PC")
    }

    /// A shutdown says why it asks; ⌘Q from the Dock or AppleScript does not.
    func testAShutdownIsToldFromAQuit() {
        func quit() -> NSAppleEventDescriptor {
            NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                                   eventID: AEEventID(kAEQuitApplication),
                                   targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                   transactionID: AETransactionID(kAnyTransactionID))
        }
        XCTAssertFalse(AppDelegate.isSystemQuit(nil))
        XCTAssertFalse(AppDelegate.isSystemQuit(quit()))
        let shutdown = quit()
        shutdown.setAttribute(NSAppleEventDescriptor(enumCode: OSType(kAEShutDown)),
                              forKeyword: AEKeyword(kAEQuitReason))
        XCTAssertTrue(AppDelegate.isSystemQuit(shutdown))
    }
}
