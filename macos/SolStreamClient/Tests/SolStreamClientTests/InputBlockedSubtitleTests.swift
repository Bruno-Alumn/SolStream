import DesignSystem
import XCTest
@testable import AgentChannel
@testable import SolStreamClient

/// While the PC says its input is blocked, every stream window says so in
/// its subtitle, ahead of a window covering the picture or gone from it.
final class InputBlockedSubtitleTests: XCTestCase {
    func testTheSubtitleSaysWhatMatters() {
        XCTAssertEqual(AppWindow.subtitle(inputBlocked: nil, offScreen: nil, occludedBy: nil), "")
        XCTAssertEqual(AppWindow.subtitle(inputBlocked: nil, offScreen: nil, occludedBy: ""), "")
        XCTAssertEqual(AppWindow.subtitle(inputBlocked: nil, offScreen: nil, occludedBy: "Task Manager"),
                       "⚠ Task Manager in front")
        XCTAssertEqual(AppWindow.subtitle(inputBlocked: "Input blocked on the PC", offScreen: nil,
                                          occludedBy: nil),
                       "⚠ Input blocked on the PC")
        XCTAssertEqual(AppWindow.subtitle(inputBlocked: "Input blocked on the PC",
                                          offScreen: .minimised, occludedBy: "Task Manager"),
                       "⚠ Input blocked on the PC")
    }

    /// Minimized on the PC, a window has nothing in front of it, whatever an
    /// older host says of the desktop where it was.
    func testMinimisedWinsOverWhatIsInFront() {
        XCTAssertEqual(AppWindow.subtitle(inputBlocked: nil, offScreen: .minimised,
                                          occludedBy: "Program Manager"),
                       "⚠ Minimized on the PC")
        XCTAssertEqual(AppWindow.subtitle(inputBlocked: nil, offScreen: .hidden, occludedBy: nil),
                       "⚠ Hidden on the PC")
    }

    /// An administrator's app in front is named, since clicking another app
    /// clears it; the other reasons are input blocked outright.
    func testTheShortWords() {
        XCTAssertEqual(AppDelegate.inputBlockedShort("elevated", app: "Task Manager"),
                       "Task Manager runs as administrator")
        XCTAssertEqual(AppDelegate.inputBlockedShort("elevated", app: nil), "Input blocked on the PC")
        XCTAssertEqual(AppDelegate.inputBlockedShort("secureDesktop", app: nil),
                       "Input blocked on the PC")
        XCTAssertNil(AppDelegate.inputBlockedShort(nil, app: nil))
    }

    /// Typing that lands in another app on the PC: said before that app is
    /// said to be in front, and after what stops the input altogether.
    func testTypingThatGoesElsewhere() {
        XCTAssertEqual(AppWindow.subtitle(inputBlocked: nil, offScreen: nil,
                                          typingGoesTo: "Firefox", occludedBy: "Some page"),
                       "⚠ Typing goes to Firefox")
        XCTAssertEqual(AppWindow.subtitle(inputBlocked: "Input blocked on the PC", offScreen: nil,
                                          typingGoesTo: "Firefox", occludedBy: nil),
                       "⚠ Input blocked on the PC")
        XCTAssertEqual(AppWindow.subtitle(inputBlocked: nil, offScreen: .minimised,
                                          typingGoesTo: "Firefox", occludedBy: nil),
                       "⚠ Minimized on the PC")
    }

    /// Only in the window being typed in, and not while the PC is still being
    /// asked for the keyboard: coming back to the window is what fixes it.
    func testTypingElsewhereIsSaidWhereOneTypes() {
        XCTAssertEqual(AppWindow.typingGoesTo("Firefox", hasKeyboard: true, askedFor: false), "Firefox")
        XCTAssertNil(AppWindow.typingGoesTo("Firefox", hasKeyboard: false, askedFor: false))
        XCTAssertNil(AppWindow.typingGoesTo("Firefox", hasKeyboard: true, askedFor: true))
        XCTAssertNil(AppWindow.typingGoesTo(nil, hasKeyboard: true, askedFor: false))
        XCTAssertTrue(AppWindow.typingNote("Firefox").contains("goes to Firefox on the PC"))
    }

    /// A warning is never pushed out of the title bar by the app's title. One
    /// point a letter here, so a room is a count of them.
    func testAWarningKeepsItsPlaceBesideALongTitle() {
        let page = String(repeating: "A long page title ", count: 20)
        let warning = "⚠ Typing goes to Firefox"
        func shown(_ title: String, _ warning: String, room: CGFloat) -> (title: String, subtitle: String) {
            AppWindow.titleBar(title: title, warning: warning, room: room) { CGFloat($0.count) }
        }
        // Nothing to warn of: the title as it is, for AppKit to cut.
        XCTAssertTrue(shown(page, "", room: 10) == (page, ""))
        // Room for both.
        XCTAssertTrue(shown("Pad", warning, room: 200) == ("Pad", warning))
        // The title gives way, by no more than it must.
        let cut = shown(page, warning, room: 200)
        XCTAssertEqual(cut.subtitle, warning)
        XCTAssertTrue(cut.title.hasPrefix("A long page title ") && cut.title.hasSuffix("…"))
        let total = cut.title.count + 3 + warning.count
        XCTAssertLessThanOrEqual(total, 200)
        XCTAssertGreaterThan(total, 196)
        // Too narrow for both: the warning alone, where the title was.
        XCTAssertTrue(shown(page, warning, room: 60) == (warning, ""))
        XCTAssertTrue(shown("", warning, room: 200) == ("", warning))
        // Too narrow for that too: cut, rather than run under the pill.
        XCTAssertTrue(shown(page, warning, room: 20) == ("⚠ Typing goes to Fi…", ""))
    }

    func testThePushIsUnderstoodAndSkippable() {
        XCTAssertTrue(AgentConnection.understoodPushes.split(separator: " ")
            .contains("keyboardElsewhere"))
        XCTAssertTrue(AgentConnection.skippablePushes.contains("keyboardElsewhere"))
    }


    /// Said by VoiceOver when only the title bar tells of it: the others have
    /// a note that is.
    func testAWarningWithNoNoteIsSaid() {
        func said(_ blocked: String? = nil, _ off: OffScreenWatch.Reason? = nil,
                  _ typing: String? = nil, _ front: String? = nil) -> String? {
            AppWindow.unnotedWarning(
                AppWindow.subtitle(inputBlocked: blocked, offScreen: off, typingGoesTo: typing,
                                   occludedBy: front),
                inputBlocked: blocked, typingGoesTo: off == nil ? typing : nil)
        }
        XCTAssertNil(said())
        XCTAssertEqual(said(nil, nil, nil, "Task Manager"), "Task Manager in front")
        XCTAssertEqual(said(nil, .minimised, "Word", "Word"), "Minimized on the PC")
        XCTAssertNil(said(nil, nil, "Word", "Word"))
        XCTAssertNil(said("Locked", .minimised, nil, "Word"))
    }

    @MainActor
    func testAWarningIsSaidOnceItStandsAndSomebodyHearsIt() {
        var said: [String] = []
        let voice = WarningVoice(settles: 0.1, voice: DS.Announcer { text, _ in said.append(text) })
        func settle(until lines: Int? = nil) {
            let end = Date().addingTimeInterval(lines == nil ? 0.4 : 10)
            while Date() < end, lines.map({ said.count < $0 }) ?? true {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            }
        }
        voice.take("Firefox in front", heard: true)
        voice.take(nil, heard: true)
        settle()
        XCTAssertEqual(said, [], "gone again at once")
        voice.take("Firefox in front", heard: false)
        settle()
        XCTAssertEqual(said, [])
        voice.take("Firefox in front", heard: true)
        settle(until: 1)
        voice.take("Firefox in front", heard: true)
        settle()
        XCTAssertEqual(said, ["Firefox in front"])
        voice.take(nil, heard: true)
        voice.take("Firefox in front", heard: true)
        settle(until: 2)
        settle()
        XCTAssertEqual(said.count, 2, "news again")
    }
}
