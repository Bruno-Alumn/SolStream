import AppKit
import XCTest
@testable import InputCapture

/// The README is the page Help › SolStream Help opens, and the shortcuts it
/// gives for menu items have to be ones the Mac keeps.
final class ReadmeShortcutTests: XCTestCase {
    /// It gave Host › Switch App… as ⌘O and Host › Disconnect as ⌘D. In a
    /// stream a bare ⌘ key goes to the PC as Control, so following it sent
    /// Ctrl+O or Ctrl+D to the Windows app and nothing on the Mac happened.
    func testEveryMenuShortcutInTheReadmeStaysOnTheMac() throws {
        let readme = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("README.md")
        let text = try String(contentsOf: readme, encoding: .utf8)
        // A bold menu path, "Host › Switch App…", then its keys in brackets.
        let pattern = try NSRegularExpression(
            pattern: #"(?:\*\*|<b>)([^*<|]+ › [^*<|]+)(?:\*\*|</b>) \(((?:<kbd>[^<]+</kbd>)+)\)"#)
        let matches = pattern.matches(in: text, range: NSRange(text.startIndex..., in: text))
        var seen: [String] = []
        for match in matches {
            let title = String(text[Range(match.range(at: 1), in: text)!])
            let keys = String(text[Range(match.range(at: 2), in: text)!])
                .replacingOccurrences(of: "</kbd>", with: "")
                .components(separatedBy: "<kbd>").filter { !$0.isEmpty }
            var flags: NSEvent.ModifierFlags = []
            var letter: String?
            for key in keys {
                switch key {
                case "⌘": flags.insert(.command)
                case "⌃": flags.insert(.control)
                case "⌥": flags.insert(.option)
                case "⇧": flags.insert(.shift)
                default: letter = key
                }
            }
            // 0x00 is A: the letter decides, as it does for a real key press.
            XCTAssertTrue(InputCapture.isReserved(keyCode: 0x00, flags: flags, characters: letter),
                          "\(title): \(keys.joined()) is sent to the PC, so it can't be this item's key")
            seen.append(title)
        }
        // The pattern still finds what it is there to check.
        XCTAssertTrue(seen.contains("Host › Switch App…"), "\(seen)")
        XCTAssertTrue(seen.contains("Host › Disconnect"), "\(seen)")
    }
}
