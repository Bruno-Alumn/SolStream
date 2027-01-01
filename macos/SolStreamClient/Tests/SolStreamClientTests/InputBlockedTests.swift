import AppKit
import XCTest
@testable import AgentChannel
@testable import SolStreamClient

/// What the window says when the PC says its input is blocked.
final class InputBlockedTests: XCTestCase {
    func testEachReasonSaysWhatToDo() {
        let secure = AppDelegate.inputBlockedNote("secureDesktop", app: nil)
        XCTAssertTrue(secure?.contains("Answer it at the PC") == true)
        XCTAssertTrue(AppDelegate.inputBlockedNote("screenSaver", app: nil)?
            .contains("screen saver") == true)
        let elevated = AppDelegate.inputBlockedNote("elevated", app: "Taskmgr.exe")
        XCTAssertTrue(elevated?.hasPrefix("Taskmgr.exe runs as administrator") == true)
        XCTAssertTrue(AppDelegate.inputBlockedNote("elevated", app: "")?
            .hasPrefix("The app in front") == true)
        XCTAssertEqual(AppDelegate.inputBlockedNote(nil, app: nil),
                       "SolStream can control the PC again.")
        // A reason a newer host might add is not guessed at.
        XCTAssertNil(AppDelegate.inputBlockedNote("somethingNew", app: nil))
    }

    /// Listed in the auth line, so the host sends it; and skippable, so an
    /// unexpected one cannot desync the reply queue.
    func testThePushIsUnderstoodAndSkippable() {
        XCTAssertTrue(AgentConnection.understoodPushes.split(separator: " ").contains("inputBlocked"))
        XCTAssertTrue(AgentConnection.skippablePushes.contains("inputBlocked"))
    }

    /// Held while it lasts in the window that said it, which need not be the
    /// one in front when it is over, nor there to hear of it after a drop.
    @MainActor
    func testTheHeldNoteGoesFromEveryWindow() {
        _ = NSApplication.shared
        for reconnected in [false, true] {
            let app = AppDelegate()
            let first = AppWindow.unshown(), second = AppWindow.unshown()
            defer { app.appWindows = []; first.close(); second.close() }
            app.appWindows = [first]
            app.inputBlocked("elevated", app: "Task Manager")
            let held = AppDelegate.inputBlockedNote("elevated", app: "Task Manager")
            first.tell(held ?? "", for: nil, spoken: false)
            XCTAssertEqual(first.shownNote, held)
            app.appWindows = [second, first]
            if reconnected { app.inputBlockedReset() } else { app.inputBlocked(nil, app: nil) }
            XCTAssertNotEqual(first.shownNote, held, "still said, reconnected: \(reconnected)")
            XCTAssertFalse(app.inputBlockedShown)
        }
    }

    /// The window that holds it closes and the input is still blocked: the
    /// next says so, in full screen the only place that does. And a note for
    /// the window in front is not for one that is closing.
    @MainActor
    func testTheHeldNoteGoesOnInTheNextWindow() throws {
        _ = NSApplication.shared
        let app = AppDelegate()
        app.showsWindows = false
        app.showList = { _, _ in }
        app.agent = AgentConnection(host: "192.0.2.5")
        app.streamHost = "192.0.2.5"
        app.session = AppWindow.unshownSession()
        app.streamDisplay = RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 0, y: 0,
                                          width: 3600, height: 2338, isPrimary: true, isCaptured: true)
        let all = try (1...4).map { id in
            try XCTUnwrap(app.addAppWindow(
                target: RemoteWindow(id: id, pid: 1, title: "A", className: "A", x: 0, y: 0, width: 800,
                                     height: 600, isOccluded: false, occludedBy: nil, captionInset: 0),
                tile: CGRect(x: 0, y: 0, width: 800, height: 600)))
        }
        func closed(_ count: Int) {
            let end = Date().addingTimeInterval(10)
            while app.appWindows.count != count, Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            XCTAssertEqual(app.appWindows.count, count)
        }
        defer { app.leaveHost() }
        app.inputBlocked("elevated", app: "Task Manager")
        let held = try XCTUnwrap(app.inputBlockedNow)
        XCTAssertEqual(all.map { $0.shownNote == held }, [true, false, false, false])
        // One behind closes: it stays where it is.
        all[3].close()
        closed(3)
        XCTAssertEqual(all[..<3].map { $0.shownNote == held }, [true, false, false])
        all[0].close()
        closed(2)
        XCTAssertEqual(all[1..<3].map { $0.shownNote == held }, [true, false])

        // Another reason, as the one that holds it closes.
        all[1].close()
        app.inputBlocked("secureDesktop", app: nil)
        XCTAssertEqual(all[2].shownNote, AppDelegate.inputBlockedNote("secureDesktop", app: nil))
        closed(1)
        XCTAssertEqual(all[2].shownNote, AppDelegate.inputBlockedNote("secureDesktop", app: nil))
        // Over, and not brought back by a window that closes.
        app.inputBlocked(nil, app: nil)
        XCTAssertNotEqual(all[2].shownNote, AppDelegate.inputBlockedNote("secureDesktop", app: nil))
        XCTAssertFalse(app.inputBlockedShown)
    }

    /// A quiet note waits under the held one, and is not taken as shown while
    /// one held note replaces another.
    @MainActor
    func testAQuietNoteIsNotShownInBetween() {
        _ = NSApplication.shared
        let app = AppDelegate(), window = AppWindow.unshown()
        app.appWindows = [window]
        defer { app.appWindows = []; window.close() }
        app.inputBlocked("elevated", app: "Task Manager")
        var shown = false
        window.tellQuietly("An update is ready.") { shown = true }
        app.inputBlocked("secureDesktop", app: nil)
        XCTAssertFalse(shown)
        XCTAssertEqual(window.shownNote, AppDelegate.inputBlockedNote("secureDesktop", app: nil))
    }

    /// Nothing said of what is in front after a reconnect is nothing in front.
    @MainActor
    func testWhatWasInFrontIsForgottenOnAReconnect() {
        _ = NSApplication.shared
        let window = AppWindow.unshown()
        defer { window.close() }
        window.setOccludedBy("Windows Security")
        XCTAssertEqual(window.window?.subtitle, "⚠ Windows Security in front")
        window.forgetOcclusion()
        XCTAssertEqual(window.window?.subtitle, "")
    }
}
