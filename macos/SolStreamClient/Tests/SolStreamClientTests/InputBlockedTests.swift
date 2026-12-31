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
