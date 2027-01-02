import AppKit
import XCTest
@testable import AgentChannel
@testable import SolStreamClient

/// The token sheet's heading wraps to a second line for a long PC name
/// rather than cutting off whether the token was missing or refused.
@MainActor
final class TokenSheetHeadingTests: XCTestCase {
    func testALongNameMakesTheSheetTallerNotShorter() throws {
        let short = TokenPrompt.Sheet(host: "PC", rejected: true) { _ in }
        let long = TokenPrompt.Sheet(host: "desktop-k3j9qx.tail1a2b3c.ts.net", rejected: true) { _ in }
        let shortHeight = try XCTUnwrap(short.window.contentView).fittingSize.height
        let longHeight = try XCTUnwrap(long.window.contentView).fittingSize.height
        XCTAssertGreaterThan(longHeight, shortHeight, "the long heading did not wrap")
    }

    /// A long name on a named tailnet took both of the heading's lines, and it
    /// ended "needs…": all of it shows.
    func testTheHeadingSaysWhatIsWrongAfterALongName() throws {
        func labels(_ view: NSView) -> [NSTextField] {
            view.subviews.flatMap { labels($0) + [$0 as? NSTextField].compactMap { $0 } }
        }
        let host = "living-room-desktop-7f3k9q.tail1a2b3c.ts.net"
        for rejected in [false, true] {
            let sheet = TokenPrompt.Sheet(host: host, rejected: rejected) { _ in }
            let content = try XCTUnwrap(sheet.window.contentView)
            content.layoutSubtreeIfNeeded()
            let words = TokenPrompt.Sheet.headingText(host: host, rejected: rejected)
            let heading = try XCTUnwrap(labels(content).first { $0.stringValue == words })
            let shown = heading.frame.height
            heading.maximumNumberOfLines = 0
            XCTAssertGreaterThanOrEqual(shown, heading.intrinsicContentSize.height - 0.5,
                                        "cut short: \(words)")
        }
    }

    /// Retargeting to a long name sizes the sheet as one made for it.
    func testRetargetResizes() throws {
        let host = "desktop-k3j9qx.tail1a2b3c.ts.net"
        let sheet = TokenPrompt.Sheet(host: "PC", rejected: true) { _ in }
        sheet.retarget(host: host, rejected: true) { _ in }
        let fresh = TokenPrompt.Sheet(host: host, rejected: true) { _ in }
        XCTAssertEqual(sheet.window.frame.height, fresh.window.frame.height)
    }

    /// VoiceOver names the sheet by its heading, hidden title and all, and the
    /// field by what it takes; a retarget renames the sheet with it.
    func testTheSheetAndItsFieldHaveNames() {
        let sheet = TokenPrompt.Sheet(host: "PC", rejected: false) { _ in }
        XCTAssertEqual(sheet.window.title,
                       TokenPrompt.Sheet.headingText(host: "PC", rejected: false))
        sheet.retarget(host: "PC", rejected: true) { _ in }
        XCTAssertEqual(sheet.window.title,
                       TokenPrompt.Sheet.headingText(host: "PC", rejected: true))
        XCTAssertEqual(sheet.fieldAccessibilityLabel, "Pairing token")
    }

    /// Closing a picker, connect window, or streamed app window withdraws any
    /// attached TokenPrompt without invoking its cancel completion, and ends
    /// any other attached sheet cleanly.
    func testClosingWindowsWithdrawsOpenTokenPromptWithoutCallingCompletion() throws {
        _ = NSApplication.shared

        // 1. AppPicker.close()
        let picker = AppPicker(host: "pc", onChoose: { _ in }, onCancel: {})
        var pickerCompletions = 0
        TokenPrompt.present(host: "PC", rejected: false, over: picker.window) { _ in
            pickerCompletions += 1
        }
        XCTAssertNotNil(TokenPrompt.Sheet.showing(over: picker.window))
        picker.close()
        XCTAssertNil(TokenPrompt.Sheet.showing(over: picker.window))
        XCTAssertNil(picker.window.attachedSheet)
        XCTAssertEqual(pickerCompletions, 0)

        // Generic attached sheet on AppPicker.close()
        let genericSheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                                    styleMask: [.titled], backing: .buffered, defer: false)
        picker.window.beginSheet(genericSheet)
        XCTAssertNotNil(picker.window.attachedSheet)
        picker.close()
        XCTAssertNil(picker.window.attachedSheet)

        // 2. ConnectWindow.close()
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("solstream-token-sheet-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: folder.appendingPathComponent("defaults").path))
        let connect = ConnectWindow(onConnect: { _ in }, readTailscale: { .missing },
                                    reach: { _ in false }, defaults: defaults)
        var connectCompletions = 0
        TokenPrompt.present(host: "PC", rejected: false, over: connect.window) { _ in
            connectCompletions += 1
        }
        XCTAssertNotNil(TokenPrompt.Sheet.showing(over: connect.window))
        connect.close()
        XCTAssertNil(TokenPrompt.Sheet.showing(over: connect.window))
        XCTAssertNil(connect.window.attachedSheet)
        XCTAssertEqual(connectCompletions, 0)

        // 3. AppWindow.close()
        let appWindow = AppWindow.unshown(agent: AgentConnection(host: "127.0.0.1"))
        let parent = try XCTUnwrap(appWindow.window)
        var appCompletions = 0
        TokenPrompt.present(host: "PC", rejected: false, over: parent) { _ in
            appCompletions += 1
        }
        XCTAssertNotNil(TokenPrompt.Sheet.showing(over: parent))
        appWindow.close()
        XCTAssertNil(TokenPrompt.Sheet.showing(over: parent))
        XCTAssertNil(parent.attachedSheet)
        XCTAssertEqual(appCompletions, 0)
    }
}
