import AppKit
import XCTest
@testable import AgentChannel
@testable import MediaSession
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
        // Held by the app alone, as they are in it: one that closes is gone
        // once it is off the app's list, and what it said with it.
        autoreleasepool {
            for id in 1...4 as ClosedRange<UInt64> {
                XCTAssertNotNil(app.addAppWindow(
                    target: RemoteWindow(id: id, pid: 1, title: "A", className: "A", x: 0, y: 0, width: 800,
                                         height: 600, isOccluded: false, occludedBy: nil, captionInset: 0),
                    tile: CGRect(x: 0, y: 0, width: 800, height: 600)))
            }
        }
        defer { app.leaveHost() }
        func say(_ reason: String?) {
            autoreleasepool { app.inputBlocked(reason, app: "Task Manager") }
        }
        func saying(_ note: String?) -> [UInt64] {
            autoreleasepool { app.appWindows.filter { $0.shownNote == note }.map(\.remoteWindowID) }
        }
        func close(_ id: UInt64, then: () -> Void = {}) throws {
            weak var window: AppWindow?
            try autoreleasepool {
                window = try XCTUnwrap(app.appWindows.first { $0.remoteWindowID == id })
                window?.close()
            }
            then()
            let end = Date().addingTimeInterval(10)
            while window != nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertNil(window, "still held by something")
            XCTAssertFalse(app.appWindows.contains { $0.remoteWindowID == id })
        }
        say("elevated")
        let held = try XCTUnwrap(app.inputBlockedNow)
        XCTAssertEqual(saying(held), [1])
        // One behind closes: it stays where it is.
        try close(4)
        XCTAssertEqual(saying(held), [1])
        try close(1)
        XCTAssertEqual(saying(held), [2])

        // Another reason, as the one that holds it closes.
        let secure = AppDelegate.inputBlockedNote("secureDesktop", app: nil)
        try close(2) {
            say("secureDesktop")
            XCTAssertEqual(saying(secure), [3])
        }
        XCTAssertEqual(saying(secure), [3])
        // Over, and not brought back by a window that closes.
        say(nil)
        XCTAssertEqual(saying(secure), [])
        XCTAssertFalse(app.inputBlockedShown)
    }

    /// The app's only window closes on the PC: the list that comes back says
    /// why it did.
    @MainActor
    func testTheListSaysTheAppClosedOnThePC() throws {
        _ = NSApplication.shared
        for onPC in [true, false] {
            let app = AppDelegate()
            app.showsWindows = false
            app.showList = { _, _ in }
            app.agent = AgentConnection(host: "192.0.2.5")
            app.streamHost = "192.0.2.5"
            app.session = AppWindow.unshownSession()
            app.streamDisplay = RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 0, y: 0,
                                              width: 3600, height: 2338, isPrimary: true, isCaptured: true)
            defer { app.leaveHost() }
            autoreleasepool {
                XCTAssertNotNil(app.addAppWindow(
                    target: RemoteWindow(id: 1, pid: 1, title: "Inbox", className: "A", x: 0, y: 0, width: 800,
                                         height: 600, isOccluded: false, occludedBy: nil, captionInset: 0),
                    tile: CGRect(x: 0, y: 0, width: 800, height: 600)))
            }
            autoreleasepool {
                if onPC {
                    app.appWindows.first?.hostWindowClosed(noticedBy: "push")
                } else {
                    app.appWindows.first?.close()
                }
            }
            let end = Date().addingTimeInterval(10)
            while app.picker == nil, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            let list = try XCTUnwrap(app.picker)
            XCTAssertEqual(list.note, onPC ? "Inbox is no longer open on the PC." : nil)
        }
    }

    private func streaming() -> AppDelegate {
        _ = NSApplication.shared
        let app = AppDelegate()
        app.showsWindows = false
        app.showList = { _, _ in }
        app.agent = AgentConnection(host: "192.0.2.5")
        app.streamHost = "192.0.2.5"
        app.session = AppWindow.unshownSession()
        app.streamDisplay = RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 0, y: 0,
                                          width: 3600, height: 2338, isPrimary: true, isCaptured: true)
        return app
    }

    /// Held by the app alone, as in use.
    private func open(_ id: UInt64, _ title: String = "A", in app: AppDelegate, quietly: Bool = false,
                      ownedBy owner: UInt64? = nil) {
        autoreleasepool {
            let window = app.addAppWindow(
                target: RemoteWindow(id: id, pid: 1, title: title, className: "A", x: 0, y: 0, width: 800,
                                     height: 600, isOccluded: false, occludedBy: nil, captionInset: 0),
                tile: CGRect(x: 0, y: 0, width: 800, height: 600), quietly: quietly)
            XCTAssertNotNil(window)
            window?.ownerID = owner
        }
    }

    private func wait(_ what: String, until holds: () -> Bool) {
        let end = Date().addingTimeInterval(10)
        while !holds(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertTrue(holds(), what)
    }

    /// Blocked before the app was opened, it is still held while it lasts:
    /// shown for 8 seconds, it was gone with the clicks still going nowhere.
    /// In one window at a time, and back after another note shown over it.
    @MainActor
    func testTheNoteIsHeldInTheWindowOpenedMeanwhile() throws {
        let app = streaming()
        defer { app.leaveHost() }
        app.inputBlocked("elevated", app: "Task Manager")
        let held = try XCTUnwrap(app.inputBlockedNow)
        func saying(_ note: String) -> [UInt64] {
            autoreleasepool { app.appWindows.filter { $0.shownNote == note }.map(\.remoteWindowID) }
        }
        open(1, in: app)
        XCTAssertEqual(saying(held), [1])
        XCTAssertTrue(app.inputBlockedShown)
        autoreleasepool { app.appWindows[0].tell("Saved a.txt", for: 0.05) }
        XCTAssertEqual(saying("Saved a.txt"), [1])
        wait("it is back") { saying(held) == [1] }

        open(2, in: app)
        XCTAssertEqual(saying(held), [2])
        // By itself, and not where anyone looks.
        open(3, in: app, quietly: true)
        XCTAssertEqual(saying(held), [2])
        autoreleasepool { app.appWindows.first { $0.remoteWindowID == 2 }?.close() }
        wait("the next holds it") { saying(held) == [1] }

        app.inputBlocked(nil, app: nil)
        let over = try XCTUnwrap(AppDelegate.inputBlockedNote(nil, app: nil))
        XCTAssertEqual(saying(over), [1])
        // Nor held under that one.
        autoreleasepool { app.appWindows[0].tell("Saved b.txt", for: 0.05) }
        wait("nothing is left") { app.appWindows[0].shownNote == nil }
    }

    /// Blocked again a moment after: the word that it was over does not stay
    /// up for its 8 seconds, over the reason it is not. Another note does.
    @MainActor
    func testBlockedAgainIsNotSaidToBeOver() throws {
        let app = streaming()
        defer { app.leaveHost() }
        open(1, in: app)
        func shown() -> String? { autoreleasepool { app.appWindows.first?.shownNote } }
        app.inputBlocked("elevated", app: "Task Manager")
        app.inputBlocked(nil, app: nil)
        XCTAssertEqual(shown(), AppDelegate.inputBlockedNote(nil, app: nil))
        app.inputBlocked("secureDesktop", app: nil)
        XCTAssertEqual(shown(), AppDelegate.inputBlockedNote("secureDesktop", app: nil))

        autoreleasepool { app.appWindows[0].tell("Saved a.txt") }
        app.inputBlocked("elevated", app: "Task Manager")
        XCTAssertEqual(shown(), "Saved a.txt")
    }

    /// The keyboard goes to that window, or to another application, as it does
    /// in the middle of a window opening or closing: nothing is waited for.
    private func go(to id: UInt64?, in app: AppDelegate) {
        autoreleasepool {
            let all = app.appWindows
            let had = all.filter { $0.isKey() }
            all.forEach { $0.isKey = { false } }
            had.forEach { $0.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification)) }
            guard let next = all.first(where: { $0.remoteWindowID == id }) else { return }
            next.isKey = { true }
            next.onKeyboardChange?()
        }
    }

    /// What was put off until it is over has been done.
    private func settle() {
        var passed = false
        DispatchQueue.main.async { DispatchQueue.main.async { passed = true } }
        wait("the main queue") { passed }
    }

    private func saying(_ note: String, in app: AppDelegate) -> [UInt64] {
        autoreleasepool { app.appWindows.filter { $0.shownNote == note }.map(\.remoteWindowID) }
    }

    private func waiting(in app: AppDelegate) -> [UInt64] {
        autoreleasepool { app.appWindows.filter { $0.hasQuietNote }.map(\.remoteWindowID) }
    }

    private let noSound = HostNotes.text(for: .noSoundDevice)

    /// Two windows, the first with the keyboard, the blocked note, and under
    /// it one that can wait.
    private func blockedWithOneWaiting() -> AppDelegate {
        let app = streaming()
        open(1, in: app)
        open(2, in: app)
        go(to: 1, in: app)
        app.inputBlocked("elevated", app: "Task Manager")
        app.pictureLive = true
        app.hostConditionsChanged(.noSoundDevice)
        settle()
        XCTAssertEqual(saying(app.inputBlockedNow ?? "", in: app), [1])
        XCTAssertEqual(waiting(in: app), [1])
        XCTAssertEqual(saying(noSound, in: app), [])
        return app
    }

    /// A note that can wait goes along to the window the person goes to. Left
    /// waiting in the first, it came up there once the blocked note had gone,
    /// behind the one being used, and was never said again.
    @MainActor
    func testAWaitingNoteFollowsTheKeyboard() throws {
        let app = blockedWithOneWaiting()
        defer { app.leaveHost() }
        // Another application is in front, and the block ends: kept for later.
        go(to: nil, in: app)
        app.inputBlocked(nil, app: nil)
        settle()
        XCTAssertEqual(waiting(in: app), [])
        app.inputBlocked("elevated", app: "Task Manager")
        go(to: 1, in: app)
        settle()
        XCTAssertEqual(waiting(in: app), [1])

        // A third window takes the keyboard as it opens, and then the note
        // that the input is blocked: the other waits there too, and comes back
        // from there, so it was not taken as told in between.
        open(3, in: app)
        go(to: 3, in: app)
        settle()
        XCTAssertEqual(saying(noSound, in: app), [])
        XCTAssertEqual(waiting(in: app), [3])
        go(to: 2, in: app)
        settle()
        // Not blocked there: shown, for its time, and said once.
        XCTAssertEqual(saying(noSound, in: app), [2])
        go(to: 1, in: app)
        settle()
        XCTAssertEqual(saying(noSound, in: app), [2])
        XCTAssertEqual(waiting(in: app), [2])
    }

    /// The keyboard is in the next window before the blocked note is: as the
    /// first one closes, and as one is shown and only then given the note.
    @MainActor
    func testAWaitingNoteIsNotSpentAsTheBlockedOneMoves() throws {
        for closes in [true, false] {
            let app = blockedWithOneWaiting()
            defer { app.leaveHost() }
            if closes {
                autoreleasepool { app.appWindows[0].close() }
                go(to: 2, in: app)
                wait("it is gone") { app.appWindows.count == 1 }
            } else {
                go(to: 2, in: app)
                app.inputBlocked("secureDesktop", app: nil)
            }
            settle()
            XCTAssertEqual(saying(app.inputBlockedNow ?? "", in: app), [2])
            XCTAssertEqual(waiting(in: app), [2])
            // Not told yet: it goes along once more, and is shown in the end.
            open(3, in: app)
            go(to: 3, in: app)
            settle()
            XCTAssertEqual(waiting(in: app), [3])
            app.inputBlockedReset()
            XCTAssertEqual(saying(noSound, in: app), [3])
        }
    }

    /// As it closes, one was to be offered already: for its dialog losing the
    /// keyboard just before, or a word from the PC.
    @MainActor
    func testAWaitingNoteIsNotSpentWhenOneWasDueAsTheWindowCloses() throws {
        let app = blockedWithOneWaiting()
        defer { app.leaveHost() }
        autoreleasepool {
            app.appWindows[0].onKeyboardChange?()
            app.appWindows[0].close()
        }
        go(to: 2, in: app)
        wait("it is gone") { app.appWindows.count == 1 }
        settle()
        try assertOnlyWaiting(in: 2, of: app)
    }

    /// The window takes along a dialog of its that holds the blocked note, and
    /// the keyboard goes from one to the other to the next.
    @MainActor
    func testAWaitingNoteIsNotSpentAsADialogGoesAlong() throws {
        let app = blockedWithOneWaiting()
        defer { app.leaveHost() }
        autoreleasepool { app.appWindows[0].holdNote("Receiving a.mov… 4%", as: .receiving) }
        open(4, in: app, ownedBy: 1)
        settle()
        XCTAssertEqual(saying(app.inputBlockedNow ?? "", in: app), [4])
        XCTAssertEqual(waiting(in: app), [1])
        autoreleasepool { app.appWindows[0].close() }
        // Run once the first is gone and has closed its dialog.
        DispatchQueue.main.async { self.go(to: 2, in: app) }
        go(to: 4, in: app)
        wait("both are gone") { app.appWindows.count == 1 }
        settle()
        try assertOnlyWaiting(in: 2, of: app)
    }

    /// The blocked note is there, and the other under it has not been told:
    /// it still goes along, and is shown in the end.
    private func assertOnlyWaiting(in id: UInt64, of app: AppDelegate) throws {
        XCTAssertEqual(saying(try XCTUnwrap(app.inputBlockedNow), in: app), [id])
        XCTAssertEqual(waiting(in: app), [id])
        open(9, in: app)
        go(to: 9, in: app)
        settle()
        XCTAssertEqual(waiting(in: app), [9])
        app.inputBlockedReset()
        XCTAssertEqual(saying(noSound, in: app), [9])
    }

    /// Under the word that typing goes to another app, which is taken back as
    /// the keyboard leaves: what waited there is not let out behind.
    @MainActor
    func testAWaitingNoteIsNotLetOutAsTheKeyboardLeaves() throws {
        let app = streaming()
        defer { app.leaveHost() }
        open(1, in: app)
        open(2, in: app)
        go(to: 1, in: app)
        app.keyboardElsewhere("Notepad")
        XCTAssertEqual(saying(AppWindow.typingNote("Notepad"), in: app), [1])
        app.pictureLive = true
        app.hostConditionsChanged(.noSoundDevice)
        settle()
        XCTAssertEqual(waiting(in: app), [1])
        go(to: nil, in: app)
        XCTAssertEqual(saying(noSound, in: app), [])
        go(to: 2, in: app)
        settle()
        XCTAssertEqual(saying(noSound, in: app), [2])
    }

    /// The window that shows one closes, in front or behind: the next one is
    /// told then, and does not wait for the keyboard to go anywhere.
    @MainActor
    func testTheNextNoteIsToldWhenTheWindowCloses() throws {
        for behind in [false, true] {
            let app = streaming()
            defer { app.leaveHost() }
            open(1, in: app)
            open(2, in: app)
            go(to: 1, in: app)
            app.pictureLive = true
            app.hostConditionsChanged([.noSoundDevice, .softwareEncoder])
            settle()
            XCTAssertEqual(saying(noSound, in: app), [1])
            if behind {
                go(to: 2, in: app)
                settle()
                XCTAssertEqual(waiting(in: app), [1])
            }
            autoreleasepool { app.appWindows[0].close() }
            if !behind { go(to: 2, in: app) }
            wait("it is gone") { app.appWindows.count == 1 }
            settle()
            XCTAssertEqual(saying(HostNotes.text(for: .softwareEncoder), in: app), [2], "behind: \(behind)")
        }
    }

    /// The app closes on the PC with a dialog of its in a window of its own,
    /// which goes last: the list still says why it is back. A window of
    /// another app closed here later is no reason to.
    @MainActor
    func testTheListSaysTheAppClosedWithItsDialog() throws {
        for dialog in [true, false] {
            let app = streaming()
            defer { app.leaveHost() }
            open(1, "Inbox", in: app)
            open(2, "Print", in: app, ownedBy: dialog ? 1 : nil)
            autoreleasepool { app.appWindows[0].hostWindowClosed(noticedBy: "push") }
            if !dialog {
                wait("it is gone") { app.appWindows.count == 1 }
                autoreleasepool { app.appWindows[0].close() }
            }
            wait("the list is back") { app.picker != nil }
            XCTAssertEqual(app.picker?.note, dialog ? "Inbox is no longer open on the PC." : nil)
        }
    }

    /// A quiet note waits under the held one, and is not taken as shown while
    /// one held note replaces another.
    @MainActor
    func testAQuietNoteIsNotShownInBetween() {
        _ = NSApplication.shared
        let app = AppDelegate(), window = AppWindow.unshown()
        window.isKey = { true }
        app.appWindows = [window]
        defer { app.appWindows = []; window.close() }
        app.inputBlocked("elevated", app: "Task Manager")
        var shown = false
        window.tellQuietly("An update is ready.") { shown = true }
        app.inputBlocked("secureDesktop", app: nil)
        XCTAssertFalse(shown)
        XCTAssertTrue(window.hasQuietNote)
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
