import AppKit
import XCTest
@testable import AgentChannel
@testable import SolStreamClient

/// Add App: the picker over a running stream, what it lists, when it may be
/// chosen, and what waits behind a launch on the channel.
final class AddAppTests: XCTestCase {
    private let display = RemoteDisplay(name: #"\\.\DISPLAY13"#, adapter: "Virtual Display Driver",
                                        x: 3440, y: 0, width: 3600, height: 2338,
                                        isPrimary: false, isCaptured: true)
    private var canvas: CGRect { AppDelegate.displayRect(display) }

    private func window(_ id: UInt64) -> RemoteWindow {
        RemoteWindow(id: id, pid: 100, title: "App \(id)", className: "Window",
                     x: 0, y: 0, width: 800, height: 600,
                     isOccluded: false, occludedBy: nil, captionInset: 31)
    }

    // MARK: Menu

    func testAddAppNeedsAStreamWindowsCanBeAddedTo() {
        XCTAssertTrue(AppDelegate.addAppAllowed(gate: .open(hidesCard: true), launching: false))
        XCTAssertTrue(AppDelegate.addAppAllowed(gate: .open(hidesCard: false), launching: false),
                      "a stalled picture still takes a window; its card stays up")
        XCTAssertFalse(AppDelegate.addAppAllowed(gate: .refuse("the stream has ended"),
                                                 launching: false))
        XCTAssertFalse(AppDelegate.addAppAllowed(gate: .refuse("nothing is streaming now"),
                                                 launching: false))
    }

    func testNotWhileAnAppIsStartingForIt() {
        XCTAssertFalse(AppDelegate.addAppAllowed(gate: .open(hidesCard: true), launching: true),
                       "a second launch waits behind the first on the PC")
    }

    func testTheDelegateHasTheAction() {
        XCTAssertTrue(AppDelegate().responds(to: NSSelectorFromString("addApp")))
    }

    // MARK: Picker

    func testThePickerSaysItAdds() {
        XCTAssertEqual(AppPicker.wording(adding: false).heading, "Choose an app")
        XCTAssertEqual(AppPicker.wording(adding: false).back, "Back")
        XCTAssertEqual(AppPicker.wording(adding: true).heading, "Add a window to the stream")
        XCTAssertEqual(AppPicker.wording(adding: true).back, "Cancel")
    }

    func testTheWindowCarriesItForTheWindowMenu() {
        _ = NSApplication.shared
        let picker = AppPicker(host: "pc", adding: true, onChoose: { _ in }, onCancel: {})
        XCTAssertTrue(picker.adding)
        XCTAssertEqual(picker.window.subtitle, "Add a window to the stream")
        let plain = AppPicker(host: "pc", onChoose: { _ in }, onCancel: {})
        XCTAssertFalse(plain.adding)
        XCTAssertEqual(plain.window.subtitle, "Choose an app")
    }

    func testStreamedWindowsAreNotListed() {
        let listed = AppDelegate.addable([window(1), window(2), window(3)], streamed: [2, 9])
        XCTAssertEqual(listed.map(\.id), [1, 3])
        XCTAssertEqual(AppDelegate.addable([window(1)], streamed: []).map(\.id), [1])
    }

    // MARK: Room before a launch

    func testRoomForAnotherOnAStreamWithSpace() {
        let one = [CGRect(x: canvas.minX, y: canvas.minY, width: 1200, height: 900)]
        guard case .add(let frame) = AppDelegate.roomForAnother(streamed: one, canvas: canvas) else {
            return XCTFail("a display with most of it free has room")
        }
        XCTAssertTrue(canvas.contains(frame))
        XCTAssertFalse(frame.intersects(one[0]))
    }

    func testNoLaunchOnAFullStream() {
        let eight = (0..<TileAllocator.maxWindows).map {
            CGRect(x: canvas.minX + CGFloat($0) * 10, y: canvas.minY, width: 5, height: 5)
        }
        XCTAssertEqual(AppDelegate.roomForAnother(streamed: eight, canvas: canvas), .full)
    }

    func testNoLaunchWithNoRoomLeft() {
        XCTAssertEqual(AppDelegate.roomForAnother(streamed: [canvas], canvas: canvas), .noRoom)
    }

    func testWhatARefusalSays() {
        XCTAssertNil(AppDelegate.refusal(.add(.zero), adding: "Notepad"))
        XCTAssertNil(AppDelegate.refusal(.alreadyStreamed, adding: "Notepad"),
                     "a window on screen already only comes forward")
        XCTAssertEqual(AppDelegate.refusal(.full, adding: "Notepad"),
                       "SolStream can show \(TileAllocator.maxWindows) windows from a PC at once. "
                           + "Close one to add Notepad.")
        XCTAssertTrue(AppDelegate.refusal(.noRoom, adding: "Notepad")?.contains("no room") == true)
    }

    // MARK: What waits behind a launch

    func testFocusGoesAtOnceWithNoLaunchOut() {
        var hold = LaunchHold()
        XCTAssertFalse(hold.isLaunching)
        XCTAssertTrue(hold.focus(7))
        XCTAssertNil(hold.heldFocus)
    }

    func testOnlyTheNewestFocusWaitsForTheLaunch() {
        var hold = LaunchHold()
        hold.launchStarted()
        XCTAssertTrue(hold.isLaunching)
        XCTAssertFalse(hold.focus(1))
        XCTAssertFalse(hold.focus(2))
        XCTAssertFalse(hold.focus(3))
        XCTAssertEqual(hold.launchEnded(), 3, "the window clicked last is the one that gets it")
        XCTAssertFalse(hold.isLaunching)
        XCTAssertNil(hold.launchEnded(), "sent once, not again")
        XCTAssertTrue(hold.focus(4))
    }

    func testHeldUntilTheLastLaunchIsAnswered() {
        var hold = LaunchHold()
        hold.launchStarted()
        hold.launchStarted()
        XCTAssertFalse(hold.focus(5))
        XCTAssertNil(hold.launchEnded(), "the second launch is still ahead of it")
        XCTAssertTrue(hold.isLaunching)
        XCTAssertEqual(hold.launchEnded(), 5)
    }

    func testALaunchWithNothingHeldSendsNothing() {
        var hold = LaunchHold()
        hold.launchStarted()
        XCTAssertNil(hold.launchEnded())
        XCTAssertNil(hold.launchEnded(), "an extra answer does not go below none")
        XCTAssertEqual(hold.launches, 0)
    }

    // MARK: Adding an app that is streamed already

    private func titled(_ id: UInt64, _ title: String, pid: Int = 100) -> RemoteWindow {
        RemoteWindow(id: id, pid: pid, title: title, className: "Window",
                     x: 0, y: 0, width: 800, height: 600,
                     isOccluded: false, occludedBy: nil, captionInset: 31)
    }

    func testAnAppStreamedAlreadyIsNotFoundOpenInItsStreamedWindow() {
        let windows = [titled(1, "Untitled - Notepad"), titled(7, "Inbox - Mail", pid: 200)]
        let addable = AppDelegate.addable(windows, streamed: [1])
        XCTAssertNil(LaunchMatch.existing("Notepad", in: addable),
                     "its only window is on screen: launched for another")
        XCTAssertEqual(LaunchMatch.existing("Mail", in: addable)?.id, 7)
    }

    func testAnotherWindowOfAStreamedAppIsAddedAsItIs() {
        let windows = [titled(1, "Untitled - Notepad"), titled(2, "notes.txt - Notepad")]
        XCTAssertEqual(LaunchMatch.existing("Notepad",
                                            in: AppDelegate.addable(windows, streamed: [1]))?.id, 2)
    }

    // MARK: Windows an app opens by itself

    private let notepad = AppLink(host: "pc", name: "Notepad", path: #"C:\Notepad.lnk"#)
    private let mail = AppLink(host: "pc", name: "Mail", path: #"C:\Mail.lnk"#)

    func testAWindowTheAppOpenedTakesItsLink() {
        let streamed: [(id: UInt64, pid: Int, link: AppLink?)] = [(1, 10, notepad), (2, 20, mail)]
        XCTAssertEqual(AppDelegate.inheritedLink(pid: 10, parent: 1, among: streamed), notepad)
    }

    func testAWindowAnotherProgramOpenedTakesNone() {
        let streamed: [(id: UInt64, pid: Int, link: AppLink?)] = [(1, 10, notepad)]
        XCTAssertNil(AppDelegate.inheritedLink(pid: 30, parent: 1, among: streamed),
                     "a browser a click opened is not the app streamed")
    }

    func testTheParentsLinkWinsOverAnotherOfTheSameProcess() {
        let streamed: [(id: UInt64, pid: Int, link: AppLink?)] = [(1, 10, mail), (2, 10, notepad)]
        XCTAssertEqual(AppDelegate.inheritedLink(pid: 10, parent: 2, among: streamed), notepad)
    }

    func testAFollowersFollowerFindsTheLinkThroughItsProcess() {
        let streamed: [(id: UInt64, pid: Int, link: AppLink?)] = [(1, 10, notepad), (3, 10, nil)]
        XCTAssertEqual(AppDelegate.inheritedLink(pid: 10, parent: 3, among: streamed), notepad,
                       "its parent was opened by the app too, and has none of its own")
    }

    func testNothingStreamedOfThatProcessHasALink() {
        let streamed: [(id: UInt64, pid: Int, link: AppLink?)] = [(1, 10, nil)]
        XCTAssertNil(AppDelegate.inheritedLink(pid: 10, parent: 1, among: streamed))
    }

    // MARK: Try Again with several windows

    private let apps = [RemoteApp(name: "Notepad", path: #"C:\Notepad.lnk"#),
                        RemoteApp(name: "Mail", path: #"C:\Mail.lnk"#)]

    private func left(_ id: UInt64, _ link: AppLink?, pid: Int = 100) -> AppDelegate.LeftOpen {
        AppDelegate.LeftOpen(link: link, windowID: id, windowClass: "Window", pid: pid)
    }

    func testTryAgainLeavesTheOthersToComeBack() {
        let open = [left(1, notepad), left(2, mail), left(3, nil)]
        XCTAssertEqual(AppDelegate.leftOpen(open, besides: 2, opening: mail).map(\.windowID), [1, 3])
        XCTAssertEqual(AppDelegate.leftOpen(open, besides: nil, opening: nil), [],
                       "back at the list, what is chosen there is all that was asked for")
    }

    func testAWindowStillOnThePCComesBackAsItIs() {
        let windows = [titled(1, "a.txt - Notepad"), titled(2, "Inbox - Mail")]
        XCTAssertEqual(AppDelegate.choice(for: left(2, mail), windows: windows, apps: apps,
                                          streamed: [notepad]), .running(windows[1]))
        XCTAssertEqual(AppDelegate.choice(for: left(2, notepad), windows: windows, apps: apps,
                                          streamed: [notepad]), .running(windows[1]),
                       "a second window of an app on screen is one of its own")
        XCTAssertEqual(AppDelegate.choice(for: left(2, nil), windows: windows, apps: apps,
                                          streamed: []), .running(windows[1]))
    }

    func testAnAppWhoseWindowHasGoneIsStartedOnce() {
        XCTAssertEqual(AppDelegate.choice(for: left(2, mail), windows: [], apps: apps,
                                          streamed: [notepad]), .launch(apps[1]))
        XCTAssertNil(AppDelegate.choice(for: left(2, notepad), windows: [], apps: apps,
                                        streamed: [notepad]),
                     "it is back already, with the windows it opened itself")
        XCTAssertNil(AppDelegate.choice(for: left(2, nil), windows: [], apps: apps, streamed: []),
                     "a dialog that has gone has no app to start")
    }

    func testAWindowThatTookTheNumberIsNotTheOneThatWasOpen() {
        let stranger = [titled(2, "Something else", pid: 900)]
        XCTAssertEqual(AppDelegate.choice(for: left(2, mail), windows: stranger, apps: apps,
                                          streamed: []), .launch(apps[1]),
                       "after a PC restart the numbers are given out again")
    }

    func testTheWindowClickedIsToldFromOneThatTookItsNumber() {
        let clicked = left(2, mail)
        XCTAssertEqual(AppDelegate.stillThere(clicked, in: [titled(1, "a"), titled(2, "b")])?.id, 2)
        XCTAssertNil(AppDelegate.stillThere(clicked, in: [titled(2, "b", pid: 900)]))
        XCTAssertNil(AppDelegate.stillThere(clicked, in: []))
    }

    func testAPCFoundElsewhereIsWhereTheOthersComeBackFrom() {
        XCTAssertEqual(left(1, mail).at("10.0.0.9").link?.host, "10.0.0.9")
        XCTAssertNil(left(1, nil).at("10.0.0.9").link)
    }

    // MARK: - With the connection down

    /// "Reconnecting…" may not take the place of why an app was not added;
    /// that there is nothing to wait for any more takes the connection's own.
    func testWhatTheConnectionMaySayOverAFailure() {
        for reconnecting in [true, false] {
            XCTAssertTrue(AppDelegate.maySayOffline(failure: nil, reconnecting: reconnecting))
            XCTAssertFalse(AppDelegate.maySayOffline(failure: .open, reconnecting: reconnecting))
            XCTAssertTrue(AppDelegate.maySayOffline(failure: .list, reconnecting: reconnecting))
        }
        XCTAssertFalse(AppDelegate.maySayOffline(failure: .connection, reconnecting: true))
        XCTAssertTrue(AppDelegate.maySayOffline(failure: .connection, reconnecting: false))
    }

    /// A file saved while the app list is in front is said there at once, not
    /// when the PC's windows next change, and not over a failure.
    func testAListSaysWhatItIsToldAtOnce() {
        _ = NSApplication.shared
        let picker = AppPicker(host: "pc", onChoose: { _ in }, onCancel: {})
        picker.present(windows: [window(1)], apps: [])
        XCTAssertEqual(picker.statusText, "1 window open")
        picker.tell("Saved notes.txt")
        XCTAssertEqual(picker.statusText, "Saved notes.txt\n1 window open")
        // After why the list is showing at all, and not over what it waits for.
        picker.note("The app closed.")
        picker.tell("Saved more.txt")
        XCTAssertEqual(picker.statusText, "The app closed. Saved more.txt\n1 window open")
        // A file on its way leaves what became of the one before it.
        picker.receiving = "Receiving b.mov… 4%"
        XCTAssertEqual(picker.statusText, "The app closed. Saved more.txt\nReceiving b.mov… 4%\n1 window open")
        picker.receiving = nil
        XCTAssertEqual(picker.statusText, "The app closed. Saved more.txt\n1 window open")
        picker.showWaiting("Waiting for pc")
        picker.receiving = "Receiving b.mov… 5%"
        XCTAssertEqual(picker.statusText, "Waiting for pc")
        picker.receiving = nil
        picker.tell("Saved again.txt")
        XCTAssertEqual(picker.statusText, "Waiting for pc")
        picker.showFailure("Notepad isn't there")
        XCTAssertEqual(picker.failureShown, .open)
        picker.tell("Saved more.txt")
        XCTAssertEqual(picker.statusText, "Notepad isn't there")
        picker.showFailure("The connection dropped", isConnection: true)
        XCTAssertEqual(picker.failureShown, .connection)
        picker.connectionIsBack()
        XCTAssertNil(picker.failureShown)
    }
}
