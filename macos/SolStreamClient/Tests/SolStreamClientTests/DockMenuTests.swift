import XCTest
@testable import SolStreamClient

/// SolStream's Dock menu offers the apps added to the Dock, and the last
/// one opened, whatever is streaming.
final class DockMenuTests: XCTestCase {
    private let notepad = AppLink(host: "pc", name: "Notepad", path: #"C:\Notepad.lnk"#)
    private let excel = AppLink(host: "pc", name: "Excel", path: #"C:\Excel.lnk"#)
    private let paint = AppLink(host: "pc", name: "Paint", path: #"C:\Paint.lnk"#)

    func testLaunchersByNameWithTheLastFirst() {
        let entries = AppDelegate.dockOpenEntries(launchers: [notepad, excel], last: paint,
                                                  streaming: [])
        XCTAssertEqual(entries.map(\.title), ["Reopen Paint", "Open Excel", "Open Notepad"])
    }

    /// The last one is not offered twice, nor the app on screen at all.
    func testNoRepeatsAndNotWhatIsOnScreen() {
        let entries = AppDelegate.dockOpenEntries(launchers: [notepad, excel], last: notepad,
                                                  streaming: [excel])
        XCTAssertEqual(entries.map(\.title), ["Open Notepad"])
        XCTAssertTrue(AppDelegate.dockOpenEntries(launchers: [], last: nil, streaming: []).isEmpty)
    }

    /// Two PCs with an app of one name: each is named with its PC.
    func testTwinsAreNamedWithTheirPC() {
        let office = AppLink(host: "office", name: "Notepad", path: #"C:\Notepad.lnk"#)
        let entries = AppDelegate.dockOpenEntries(launchers: [notepad, office], last: nil,
                                                  streaming: [])
        XCTAssertEqual(Set(entries.map(\.title)), ["Open Notepad on pc", "Open Notepad on office"])
    }

    /// A launcher made before the app's shortcut moved is still the app on
    /// screen, and the same app as the last one: listed once, or not at all.
    func testAnOldShortcutIsStillTheSameApp() {
        let oldNotepad = AppLink(host: "PC", name: "notepad", path: #"C:\Old\Notepad.lnk"#)
        XCTAssertTrue(AppDelegate.dockOpenEntries(launchers: [oldNotepad], last: nil,
                                                  streaming: [notepad]).isEmpty)
        XCTAssertEqual(AppDelegate.dockOpenEntries(launchers: [oldNotepad, notepad], last: notepad,
                                                   streaming: []).count, 1)
    }


    /// An app added beside the first is on screen too.
    func testEveryAppOnScreenIsLeftOut() {
        let entries = AppDelegate.dockOpenEntries(launchers: [notepad, excel, paint], last: excel,
                                                  streaming: [notepad, excel])
        XCTAssertEqual(entries.map(\.title), ["Open Paint"])
    }

    /// What is on screen is read from the windows: the app a stream was
    /// opened for stops counting once its window has closed and only an app
    /// added beside it is left -- it was remembered at quit, and left out of
    /// this menu, though it was the one app not on screen.
    func testTheAppsOnScreenAreTheWindows() {
        // As opened: one window, the stream's own.
        XCTAssertEqual(AppDelegate.appsOnScreen(windowLinks: [notepad], streamLink: notepad), [notepad])
        // Excel added beside it; the app the stream was opened for is first.
        XCTAssertEqual(AppDelegate.appsOnScreen(windowLinks: [excel, notepad], streamLink: notepad),
                       [notepad, excel])
        // Notepad's window closed: Excel is what is on screen.
        XCTAssertEqual(AppDelegate.appsOnScreen(windowLinks: [excel], streamLink: notepad), [excel])
        // A window with no app of its own -- a browser Notepad's click
        // opened -- still stands for the app the stream was opened for.
        XCTAssertEqual(AppDelegate.appsOnScreen(windowLinks: [nil], streamLink: notepad), [notepad])
        XCTAssertEqual(AppDelegate.appsOnScreen(windowLinks: [excel, nil], streamLink: notepad),
                       [notepad, excel])
        // A launcher from before the shortcut moved is the same app, once.
        let oldNotepad = AppLink(host: "PC", name: "notepad", path: #"C:\Old\Notepad.lnk"#)
        XCTAssertEqual(AppDelegate.appsOnScreen(windowLinks: [oldNotepad], streamLink: notepad), [notepad])
        // A whole display names no app; nothing on screen names none.
        XCTAssertTrue(AppDelegate.appsOnScreen(windowLinks: [nil], streamLink: nil).isEmpty)
        XCTAssertTrue(AppDelegate.appsOnScreen(windowLinks: [], streamLink: notepad).isEmpty)
    }
}
