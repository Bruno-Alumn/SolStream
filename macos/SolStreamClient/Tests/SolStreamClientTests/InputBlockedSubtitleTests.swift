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

    /// Minimised on the PC, a window has nothing in front of it, whatever an
    /// older host says of the desktop where it was.
    func testMinimisedWinsOverWhatIsInFront() {
        XCTAssertEqual(AppWindow.subtitle(inputBlocked: nil, offScreen: .minimised,
                                          occludedBy: "Program Manager"),
                       "⚠ Minimised on the PC")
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
                       "⚠ Minimised on the PC")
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

    func testThePushIsUnderstoodAndSkippable() {
        XCTAssertTrue(AgentConnection.understoodPushes.split(separator: " ")
            .contains("keyboardElsewhere"))
        XCTAssertTrue(AgentConnection.skippablePushes.contains("keyboardElsewhere"))
    }

}
