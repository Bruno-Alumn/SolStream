import AppKit
import XCTest
@testable import SolStreamClient

/// A link clicked on the PC that this Mac does not open. The PC handed it over
/// and opens it nowhere else, so the click did nothing and nothing said why.
final class OpenLinkTests: XCTestCase {
    private var opened: [String] = []

    /// An app with one stream window. What it opens is noted here, not opened.
    @MainActor
    private func streaming() -> (app: AppDelegate, window: AppWindow) {
        _ = NSApplication.shared
        let app = AppDelegate(), window = AppWindow.unshown()
        app.openLink = { [unowned self] in self.opened.append($0.absoluteString) }
        app.appWindows = [window]
        addTeardownBlock { @MainActor in
            app.appWindows = []
            window.close()
        }
        return (app, window)
    }

    @MainActor
    func testAClickThatOpensNothingIsExplained() {
        let (app, window) = streaming()
        app.openLinkFromPC("https://example.com/")
        XCTAssertEqual(opened, ["https://example.com/"])
        XCTAssertNil(window.shownNote)

        app.openLinkFromPC("http://localhost:3000/")
        XCTAssertEqual(window.shownNote, AppDelegate.linkToThePCNote)
        app.openLinkFromPC("https://user:word@example.com/")
        XCTAssertEqual(window.shownNote, AppDelegate.linkRefusedNote)
        XCTAssertEqual(opened.count, 1)
    }

    /// A program on the PC that sends one after another does not keep the note
    /// up, and VoiceOver talking, for as long as it likes. Nor does it use up
    /// the links that open.
    @MainActor
    func testItIsExplainedTenTimesAMinuteAtMost() {
        let (app, window) = streaming()
        for count in 1...12 {
            app.openLinkFromPC("http://localhost/")
            XCTAssertEqual(window.shownNote, count <= 10 ? AppDelegate.linkToThePCNote : nil, "\(count)")
            window.takeBack(AppDelegate.linkToThePCNote)
        }
        app.openLinkFromPC("https://example.com/")
        XCTAssertEqual(opened, ["https://example.com/"])
    }
}
