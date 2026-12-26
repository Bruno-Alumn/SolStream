import AppKit
import XCTest
@testable import InputCapture
@testable import MediaSession
@testable import VideoDecoder

/// The Edit menu over a stream window: each item is the Windows shortcut for
/// it, and all of them are grey unless that window has the keyboard and a
/// stream to send to.
final class EditMenuTests: XCTestCase {

    /// A window that is key when the test says so: the test runner's are not.
    private final class Window: NSWindow {
        var isKey = true
        override var isKeyWindow: Bool { isKey }
    }

    private static let actions: [(String, EditCommand)] = [
        ("undo:", .undo), ("redo:", .redo), ("cut:", .cut), ("copy:", .copy),
        ("paste:", .paste), ("selectAll:", .selectAll),
    ]

    private func makeWindow() -> (Window, MetalView) {
        let window = Window(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = MetalView(frame: window.contentLayoutRect)
        window.contentView = view
        return (window, view)
    }

    // MARK: - The view's half

    func testEachItemReachesTheStream() {
        let (window, view) = makeWindow()
        var sent: [EditCommand] = []
        view.onEditCommand = { sent.append($0) }
        view.takesEditCommands = { true }
        for (name, command) in Self.actions {
            let action = Selector((name))
            XCTAssertTrue(view.responds(to: action), name)
            XCTAssertTrue(view.validateMenuItem(NSMenuItem(title: name, action: action, keyEquivalent: "")), name)
            _ = view.perform(action, with: nil)
            XCTAssertEqual(sent.last, command, name)
        }
        XCTAssertEqual(sent.count, Self.actions.count)
        window.close()
    }

    /// Settings or a popover in front leaves this window the main one, whose
    /// view the menu still asks; and a stream that has ended takes nothing.
    func testNothingIsOfferedOrSentWithoutTheKeyboardOrAStream() {
        let (window, view) = makeWindow()
        var sent: [EditCommand] = []
        var taking = true
        view.takesEditCommands = { taking }
        func expectNothing(_ why: String) {
            for (name, _) in Self.actions {
                let action = Selector((name))
                XCTAssertFalse(view.validateMenuItem(
                    NSMenuItem(title: name, action: action, keyEquivalent: "")), "\(name) \(why)")
                _ = view.perform(action, with: nil)
            }
            XCTAssertTrue(sent.isEmpty, "\(sent) \(why)")
        }
        expectNothing("with nobody to send it")
        view.onEditCommand = { sent.append($0) }
        window.isKey = false
        expectNothing("with another window key")
        window.isKey = true
        taking = false
        expectNothing("with no stream")
        window.close()
    }

    // MARK: - The capture's half

    private func makeCapture(scanCodes: Bool = true) -> InputCapture {
        let capture = InputCapture()
        capture.attach(to: NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200)))
        capture.sendsScanCodes = scanCodes
        capture.modifierFlagsNow = { [] }
        capture.isKeyPhysicallyDown = { _ in true }
        return capture
    }

    /// Each key event as "code down/up", by scan code as "s1d+".
    private func record(_ capture: InputCapture, _ body: () -> Void) -> [String] {
        var keys: [String] = []
        capture.onInput = { data in
            let bytes = [UInt8](data)
            guard bytes.count >= 6, bytes[0] == SMTInput.Kind.key.rawValue
                    || bytes[0] == SMTInput.Kind.keyScan.rawValue else { return }
            let code = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
            keys.append((bytes[0] == SMTInput.Kind.keyScan.rawValue ? "s" : "v")
                        + String(code, radix: 16) + (bytes[4] == 0 ? "-" : "+"))
        }
        body()
        return keys
    }

    private func flagsChanged(_ code: UInt16, _ flags: UInt) -> NSEvent {
        NSEvent.keyEvent(with: .flagsChanged, location: .zero,
                         modifierFlags: NSEvent.ModifierFlags(rawValue: flags), timestamp: 0,
                         windowNumber: 0, context: nil, characters: "",
                         charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
    }

    func testEachCommandIsItsWindowsShortcut() {
        let capture = makeCapture()
        capture.enableCapture()
        defer { capture.disableCapture() }
        let letters: [(EditCommand, String)] = [
            (.undo, "v5a"), (.cut, "v58"), (.copy, "v43"), (.paste, "v56"), (.selectAll, "v41"),
        ]
        for (command, key) in letters {
            XCTAssertEqual(record(capture) { capture.send(command) },
                           ["s1d+", key + "+", key + "-", "s1d-"], "\(command)")
        }
        // As ⇧⌘Z, the keys beside it in the menu.
        XCTAssertEqual(record(capture) { capture.send(.redo) },
                       ["s1d+", "s2a+", "v5a+", "v5a-", "s2a-", "s1d-"])
        // A host from before scan codes.
        capture.sendsScanCodes = false
        XCTAssertEqual(record(capture) { capture.send(.paste) }, ["va2+", "v56+", "v56-", "va2-"])
    }

    /// Ctrl that the hand is holding -- by ⌃ or by ⌘ -- is neither pressed
    /// again nor let go of, and its own release is still sent.
    func testAHeldControlIsLeftAlone() {
        for (code, bits) in [(UInt16(0x3B), NSEvent.ModifierFlags.control.rawValue | 0x1),
                             (UInt16(0x37), NSEvent.ModifierFlags.command.rawValue | 0x8)] {
            let capture = makeCapture()
            capture.enableCapture()
            defer { capture.disableCapture() }
            capture.modifierFlagsNow = { NSEvent.ModifierFlags(rawValue: bits) }
            XCTAssertEqual(record(capture) { _ = capture.handleKeyEvent(flagsChanged(code, bits)) }, ["s1d+"])
            XCTAssertEqual(record(capture) { capture.send(.copy) }, ["v43+", "v43-"])
            XCTAssertEqual(record(capture) { _ = capture.handleKeyEvent(flagsChanged(code, 0)) }, ["s1d-"])
        }
    }

    /// ⌥ would make it Ctrl+Alt+V: let go of on the PC before the letter
    /// -- and after Ctrl, or it would open the application's menu bar -- whether the
    /// menu swallowed its release or VoiceOver's keys are still held. The
    /// key that does nothing (e8) is there against the menu bar as well.
    func testOptionIsNotPartOfTheShortcut() {
        let option = NSEvent.ModifierFlags.option.rawValue | 0x20
        for now in [0, option] {
            let capture = makeCapture()
            capture.enableCapture()
            defer { capture.disableCapture() }
            capture.modifierFlagsNow = { NSEvent.ModifierFlags(rawValue: now) }
            XCTAssertEqual(record(capture) { _ = capture.handleKeyEvent(flagsChanged(0x3A, option)) }, ["s38+"])
            XCTAssertEqual(record(capture) { capture.send(.paste) },
                           ["s1d+", "ve8+", "ve8-", "s38-", "v56+", "v56-", "s1d-"])
        }
    }

    /// ⌘ let go of over the open menu, which kept its release: let go of on
    /// the PC, then Ctrl pressed for the shortcut alone.
    func testAControlLetGoOfInTheMenuIsPutRight() {
        let capture = makeCapture()
        capture.enableCapture()
        defer { capture.disableCapture() }
        let command = NSEvent.ModifierFlags.command.rawValue | 0x8
        XCTAssertEqual(record(capture) { _ = capture.handleKeyEvent(flagsChanged(0x37, command)) }, ["s1d+"])
        XCTAssertEqual(record(capture) { capture.send(.copy) },
                       ["s1d-", "s1d+", "v43+", "v43-", "s1d-"])
    }

    func testNothingIsSentWithoutTheKeyboardOrAStream() {
        let capture = makeCapture()
        XCTAssertEqual(record(capture) { capture.send(.paste) }, [], "not the key window")
        capture.enableCapture()
        defer { capture.disableCapture() }
        XCTAssertTrue(capture.takesEditCommands)
        capture.acceptsInput = { false }
        XCTAssertFalse(capture.takesEditCommands)
        XCTAssertEqual(record(capture) { capture.send(.paste) }, [], "no session")
        capture.acceptsInput = { true }
        capture.streamEnded()
        XCTAssertEqual(record(capture) { capture.send(.paste) }, [], "the stream ended")
        capture.inputBecameLive()
        XCTAssertTrue(capture.takesEditCommands)
    }

    /// Pictures that come back by themselves under "Lost the stream" bring
    /// the input back: the session never ended, so nothing else would.
    func testAStreamThatShowsPicturesAgainTakesThemAgain() {
        let capture = makeCapture()
        capture.onInput = { _ in }
        capture.enableCapture()
        defer { capture.disableCapture() }
        capture.streamEnded()
        XCTAssertFalse(capture.takesEditCommands)
        capture.streamResumed()
        XCTAssertTrue(capture.takesEditCommands)
    }
}
