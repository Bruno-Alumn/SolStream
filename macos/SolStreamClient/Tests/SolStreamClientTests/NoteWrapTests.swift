import AppKit
import XCTest
import DesignSystem
@testable import AgentChannel
@testable import SolStreamClient

/// The notes over a stream window are sentences, and the last of them says
/// what to do. On one line that was the part cut off in most windows: the
/// note wraps instead.
///
/// Laid out off screen, as `GamingCursorTests` lays the mouse note out.
final class NoteWrapTests: XCTestCase {
    private func lay(_ text: String, width: CGFloat) throws -> (NSView, CaptureHint, NSTextField) {
        let hint = CaptureHint(text: text)
        hint.isHidden = false
        hint.alphaValue = 1
        let backdrop = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 400))
        backdrop.addSubview(hint)
        NSLayoutConstraint.activate([
            hint.centerXAnchor.constraint(equalTo: backdrop.centerXAnchor),
            hint.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor, constant: -16),
            hint.widthAnchor.constraint(lessThanOrEqualTo: backdrop.widthAnchor, constant: -32),
        ])
        backdrop.layoutSubtreeIfNeeded()
        return (backdrop, hint, try XCTUnwrap(hint.subviews.first as? NSTextField))
    }

    /// The height the words need at the width the label was given.
    private func needed(_ label: NSTextField) -> CGFloat {
        let bounds = NSRect(x: 0, y: 0, width: label.frame.width, height: .greatestFiniteMagnitude)
        let cell = label.cell!.copy() as! NSTextFieldCell
        cell.wraps = true
        cell.truncatesLastVisibleLine = false
        return cell.cellSize(forBounds: bounds).height
    }

    private let secureDesktop = AppDelegate.inputBlockedNote("secureDesktop", app: nil)!
    private let folders = AppWindow.onlyFilesText
    /// The longest there is: a send that failed part way, with files across
    /// and others left out.
    private var couldNotSend: [String] {
        let name = "a-very-long-file-name-indeed-2026.final.docx"
        return [
            AppWindow.sentText(received: 118, onClipboard: true,
                               failed: [(name, AgentConnection.unreadableOnMac), ("b", nil)], leftOut: 12),
            AppWindow.sentText(received: 118, onClipboard: false,
                               failed: [(name, AgentConnection.connectionLostMidUpload)], unsent: 12,
                               leftOut: 12),
        ]
    }

    func testALongNoteWrapsInsteadOfBeingCut() throws {
        for text in [secureDesktop, folders] {
            let (backdrop, hint, label) = try lay(text, width: 600)
            XCTAssertLessThanOrEqual(hint.frame.width, 600 - 32 + 0.5)
            XCTAssertGreaterThan(hint.frame.height, CaptureHint.lineHeight,
                                 "the box is still one line high")
            XCTAssertGreaterThanOrEqual(label.frame.height, needed(label) - 0.5,
                                        "the note is cut short: \(text)")
            XCTAssertGreaterThanOrEqual(label.frame.minY, 5.5, "the words touch the box's edge")
            XCTAssertGreaterThanOrEqual(hint.frame.minY, 16 - 0.5)
            XCTAssertLessThanOrEqual(hint.frame.maxY, backdrop.bounds.maxY)
        }
    }

    /// The window can be 320 points wide; the longest note there is still
    /// all on show.
    func testTheLongestNoteFitsTheNarrowestWindow() throws {
        for text in [secureDesktop, folders] + couldNotSend
            + [AppDelegate.notShown(.noRoom, title: String(repeating: "Wide ", count: 20), fullScreen: true)!] {
            let (_, hint, label) = try lay(text, width: 320)
            XCTAssertLessThanOrEqual(hint.frame.width, 320 - 32 + 0.5)
            XCTAssertGreaterThanOrEqual(label.frame.height, needed(label) - 0.5,
                                        "the note is cut short: \(text)")
        }
    }

    /// As a stream window lays them out, with the input method's note above:
    /// that one moves up, and the words at the foot are all on show.
    func testTheNoteAboveMakesRoom() throws {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let foot = CaptureHint(text: ""), above = CaptureHint(text: "")
        let clears = AppWindow.layOutNotes(foot: foot, above: above, in: view)
        let label = try XCTUnwrap(foot.subviews.first as? NSTextField)
        clears.isActive = true
        for text in [AppWindow.typingNote("Firefox"), secureDesktop] {
            foot.text = text
            view.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(foot.frame.height, CaptureHint.lineHeight)
            XCTAssertGreaterThanOrEqual(label.frame.height, needed(label) - 0.5,
                                        "the note is cut short: \(text)")
            XCTAssertEqual(foot.frame.minY, 16)
            XCTAssertGreaterThanOrEqual(above.frame.minY, foot.frame.maxY + 12 - 0.5)
        }
        // Nothing at the foot, or one line: where it has always been.
        foot.text = "Copied."
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(above.frame.minY, 56)
        foot.text = secureDesktop
        clears.isActive = false
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(above.frame.minY, 56)
    }

    /// A short note is the one line and the box it has always been.
    func testAShortNoteIsStillOneLine() throws {
        let (_, hint, label) = try lay("Copied. Press ⌘V in the PC app.", width: 600)
        XCTAssertEqual(hint.frame.height, CaptureHint.lineHeight)
        XCTAssertLessThan(hint.frame.width, 400, "the box is wider than its words")
        XCTAssertGreaterThanOrEqual(label.frame.width, label.intrinsicContentSize.width - 0.5)
    }

    /// The window dragged wider, or narrower, lays the words out again for
    /// the new width: wrapped for the old one, they stayed on lines they no
    /// longer needed.
    func testTheWrapFollowsTheWindow() throws {
        let (backdrop, hint, label) = try lay(secureDesktop, width: 400)
        let narrow = hint.frame.height
        XCTAssertGreaterThan(narrow, CaptureHint.lineHeight)

        backdrop.setFrameSize(NSSize(width: 1000, height: 400))
        backdrop.layoutSubtreeIfNeeded()
        XCTAssertEqual(hint.frame.height, CaptureHint.lineHeight, "wide enough for one line")
        XCTAssertGreaterThanOrEqual(label.frame.width, label.intrinsicContentSize.width - 0.5)

        backdrop.setFrameSize(NSSize(width: 400, height: 400))
        backdrop.layoutSubtreeIfNeeded()
        XCTAssertEqual(hint.frame.height, narrow)
        XCTAssertGreaterThanOrEqual(label.frame.height, needed(label) - 0.5)
    }

    /// Words changed while the note is up are laid out again too: a short
    /// progress line, then the sentence that ends it.
    func testNewWordsAreLaidOutAgain() throws {
        let (backdrop, hint, _) = try lay("Sending a.txt to the PC… 40% · ⌃⌘. stops", width: 400)
        XCTAssertEqual(hint.frame.height, CaptureHint.lineHeight)
        hint.text = folders
        backdrop.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(hint.frame.height, CaptureHint.lineHeight)
        hint.text = "Sent a.txt to the PC."
        backdrop.layoutSubtreeIfNeeded()
        XCTAssertEqual(hint.frame.height, CaptureHint.lineHeight)
    }

    /// Floating notes (capture hint, transfer toast, composition banner) sit
    /// below the status/error card so recovery buttons are never obscured, and
    /// ending the stream in an error drops any active IME composition.
    func testFloatingNotesStayBelowStatusOverlayAndErrorDropsComposition() throws {
        let window = AppWindow.unshown()
        let view = try XCTUnwrap(window.metalView)
        let hints = view.subviews.compactMap { $0 as? CaptureHint }
        XCTAssertEqual(hints.count, 3, "captureHint, transferNote, and compositionNote")
        let overlay = try XCTUnwrap(view.subviews.last)
        XCTAssertFalse(overlay is CaptureHint, "StatusOverlay must be the topmost subview")
        let overlayIndex = try XCTUnwrap(view.subviews.firstIndex(of: overlay))
        for hint in hints {
            let index = try XCTUnwrap(view.subviews.firstIndex(of: hint))
            XCTAssertLessThan(index, overlayIndex, "floating note must sit below StatusOverlay")
        }

        // Active IME composition is cleared when the stream drops into an error.
        view.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.hasMarkedText())
        window.setError("Lost the connection")
        XCTAssertFalse(view.hasMarkedText())
    }
}
