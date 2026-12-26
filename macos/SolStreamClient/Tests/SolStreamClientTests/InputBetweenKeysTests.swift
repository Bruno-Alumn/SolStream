import AppKit
import Carbon.HIToolbox
import XCTest
@testable import InputCapture
@testable import MediaSession

/// What the hand does between two keys, and a key that types more than one
/// character: what reaches the PC, in packets.
final class InputBetweenKeysTests: XCTestCase {
    private var savedMode: Any?
    private var window: NSWindow!

    override func setUp() {
        super.setUp()
        savedMode = UserDefaults.standard.object(forKey: "SolStream.pointerMode")
        InputCapture.pointerMode = .desktop
    }

    override func tearDown() {
        if let savedMode {
            UserDefaults.standard.set(savedMode, forKey: "SolStream.pointerMode")
        } else {
            UserDefaults.standard.removeObject(forKey: "SolStream.pointerMode")
        }
        super.tearDown()
    }

    private func rig() -> (InputCapture, () -> [[UInt8]]) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                          styleMask: [.titled], backing: .buffered, defer: false)
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView = view
        let capture = InputCapture()
        capture.lockSystemPointer = { _ in }
        capture.attach(to: view)
        capture.sourceRect = CGRect(x: 0, y: 0, width: 800, height: 600)
        capture.canvasSize = CGSize(width: 800, height: 600)
        capture.sendsScanCodes = true
        capture.sendsKeyCharacters = true
        capture.sendsShortcutLetters = true
        capture.keyboardIsISO = { _ in false }
        capture.isKeyPhysicallyDown = { _ in false }
        capture.enableCapture()
        var packets: [[UInt8]] = []
        capture.onInput = { packets.append([UInt8]($0)) }
        return (capture, { packets })
    }

    private func key(_ type: NSEvent.EventType, _ code: UInt16, _ characters: String,
                     _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        keyEvent(code, characters, ignoring: characters, flags, type)
    }

    private func keyEvent(_ code: UInt16, _ characters: String, ignoring: String,
                          _ flags: NSEvent.ModifierFlags = [],
                          _ type: NSEvent.EventType = .keyDown) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: 0, context: nil, characters: characters,
                         charactersIgnoringModifiers: ignoring, isARepeat: false, keyCode: code)!
    }

    private func text(_ packets: [[UInt8]]) -> String {
        packets.filter { $0[0] == SMTInput.Kind.text.rawValue }.map { packet in
            String(utf16CodeUnits: stride(from: 2, to: packet.count, by: 2).map {
                UInt16(packet[$0]) << 8 | UInt16(packet[$0 + 1])
            }, count: (packet.count - 2) / 2)
        }.joined()
    }

    // US Mac: ⌥N is Alt+N; the P after it is a P, not "˜p".
    func testTheKeyAfterAnOptionDeadKeySentAsAltCarriesNoAccent() {
        let option = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x20)
        for (dead, accent, next, composed, plain, flags) in
            [(UInt16(0x2D), "˜", UInt16(0x23), "˜p", "p", NSEvent.ModifierFlags()),
             (0x0E, "´", 0x0E, "é", "e", []), (0x0E, "´", 0x0E, "É", "E", .capsLock)] {
            let (capture, packets) = rig()
            defer { capture.disableCapture() }
            capture.isOptionSymbolKey = { _ in false }   // what a US layout answers
            capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", option, .flagsChanged))
            capture.handleKeyEvent(keyEvent(dead, "", ignoring: accent, option))
            capture.handleKeyEvent(keyEvent(dead, accent, ignoring: accent, option, .keyUp))
            capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", [], .flagsChanged))
            let before = packets().count
            capture.handleKeyEvent(keyEvent(next, composed, ignoring: plain.lowercased(), flags))
            let sent = Array(packets()[before...])
            let scan = InputCapture.hostKey(forMacKey: next, isISO: false)!.scanCode
            let asLetter: [UInt8] = [8, 6, 0, UInt8(scan), 1, UInt8(InputCapture.modifiers(from: flags).rawValue),
                                     0, plain.utf8.first!]
            XCTAssertEqual(sent, [asLetter], "\(plain): \(text(sent))")
        }
    }

    // macOS keeps the 4 or the Tab; the PC sees the modifiers alone.
    private let shiftBits = NSEvent.ModifierFlags.shift.rawValue | 0x2
    private let commandBits = NSEvent.ModifierFlags.command.rawValue | 0x8

    private func isMasked(_ packets: [[UInt8]]) -> Bool {
        packets.contains { $0[0] == SMTInput.Kind.key.rawValue && $0[3] == 0xE8 }
    }

    func testAScreenshotShortcutIsNoCtrlShiftTap() throws {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        capture.handleKeyEvent(key(.flagsChanged, 0x38, "", .init(rawValue: shiftBits)))
        capture.handleKeyEvent(key(.flagsChanged, 0x37, "", .init(rawValue: shiftBits | commandBits)))
        capture.handleKeyEvent(key(.flagsChanged, 0x37, "", .init(rawValue: shiftBits)))
        capture.handleKeyEvent(key(.flagsChanged, 0x38, "", []))
        XCTAssertTrue(isMasked(packets()), "\(packets())")
        // Before either goes up, or it is Ctrl+Shift alone all the same.
        let mask = packets().firstIndex { $0[0] == SMTInput.Kind.key.rawValue }
        let release = packets().firstIndex { $0[0] == SMTInput.Kind.keyScan.rawValue && $0[4] == 0 }
        XCTAssertLessThan(try XCTUnwrap(mask), try XCTUnwrap(release))
    }

    /// Shift alone, or Ctrl alone, needs nothing.
    func testOneModifierLetGoOfIsSentByItself() {
        for (code, flags) in [(UInt16(0x38), shiftBits), (0x37, commandBits)] {
            let (capture, packets) = rig()
            defer { capture.disableCapture() }
            capture.handleKeyEvent(key(.flagsChanged, code, "", .init(rawValue: flags)))
            capture.handleKeyEvent(key(.flagsChanged, code, "", []))
            XCTAssertEqual(packets().count, 2)
        }
    }

    func testSwitchingAppsBackwardsIsNoCtrlShiftTap() {
        let (capture, packets) = rig()
        capture.handleKeyEvent(key(.flagsChanged, 0x37, "", .init(rawValue: commandBits)))
        capture.handleKeyEvent(key(.flagsChanged, 0x38, "", .init(rawValue: shiftBits | commandBits)))
        capture.disableCapture()
        XCTAssertTrue(isMasked(packets()), "\(packets())")
    }

    // One key, several code points.
    func testAKeyThatTypesSeveralCodePointsIsTypedWhole() throws {
        let shift = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.shift.rawValue | 0x2)
        for (layout, code) in [("com.apple.keylayout.Devanagari", UInt16(0x1A)),
                               ("com.apple.keylayout.Devanagari", 0x15),
                               ("com.apple.keylayout.Hebrew", 0x00)] {
            let mac = try XCTUnwrap(MacLayout.installed(layout, keyboardType: 40))
            let typed = mac.character(code, shiftKey)
            XCTAssertGreaterThan(typed.unicodeScalars.count, 1)
            let (capture, packets) = rig()
            defer { capture.disableCapture() }
            capture.keyTypes = { code, _ in mac.characters(code) }
            capture.handleKeyEvent(key(.keyDown, code, typed, shift))
            XCTAssertEqual(text(packets()), typed, "\(layout) \(packets())")
        }
    }

    // Delete takes back the accent, and nothing the PC has.
    func testDeleteAfterADeadKeyDeletesOnlyTheAccent() {
        for typed in ["´\u{7F}", "´\u{8}", "\u{7F}"] {
            let (capture, packets) = rig()
            defer { capture.disableCapture() }
            capture.handleKeyEvent(keyEvent(0x27, "", ignoring: "´"))
            capture.handleKeyEvent(keyEvent(0x27, "´", ignoring: "´", [], .keyUp))
            XCTAssertEqual(packets(), [])
            capture.handleKeyEvent(keyEvent(0x33, typed, ignoring: "\u{7F}"))
            capture.handleKeyEvent(keyEvent(0x33, "\u{7F}", ignoring: "\u{7F}", [], .keyUp))
            XCTAssertEqual(packets(), [], "Backspace went to the PC")
            capture.handleKeyEvent(keyEvent(0x33, "\u{7F}", ignoring: "\u{7F}"))
            XCTAssertEqual(packets().count, 1, "the next one deletes there")
        }
    }

    func testDeleteAfterAnAccentThatWasTypedGoesToThePC() {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        capture.handleKeyEvent(keyEvent(0x27, "", ignoring: "´"))
        capture.handleKeyEvent(keyEvent(0x0E, "é", ignoring: "e"))
        capture.handleKeyEvent(keyEvent(0x0E, "é", ignoring: "e", [], .keyUp))
        let before = packets().count
        capture.handleKeyEvent(keyEvent(0x33, "\u{7F}", ignoring: "\u{7F}"))
        XCTAssertEqual(packets().count, before + 1)
    }

    /// The window left with an accent waiting, and come back to.
    func testDeleteAfterComingBackGoesToThePC() {
        let (capture, packets) = rig()
        capture.handleKeyEvent(keyEvent(0x27, "", ignoring: "´"))
        capture.disableCapture()
        capture.enableCapture()
        defer { capture.disableCapture() }
        let before = packets().count
        capture.handleKeyEvent(keyEvent(0x33, "\u{7F}", ignoring: "\u{7F}"))
        XCTAssertEqual(packets().count, before + 1)
    }

    // An emoji, with a Control let go of in the Character Viewer.
    func testTypedTextDoesNotGoUnderAControlLetGoOf() throws {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        capture.modifierFlagsNow = { [] }
        let control = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.control.rawValue | 0x1)
        capture.handleKeyEvent(keyEvent(0x3B, "", ignoring: "", control, .flagsChanged))
        capture.sendText("😀")
        let typed = try XCTUnwrap(packets().firstIndex { $0[0] == SMTInput.Kind.text.rawValue })
        XCTAssertTrue(packets()[..<typed].contains {
            $0[0] == SMTInput.Kind.keyScan.rawValue && $0[4] == 0
        }, "typed with Ctrl down: \(packets())")
    }

    // A pinch over the status card. The event is built here, never posted.
    func testAPinchOverTheCardIsNotSent() throws {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        capture.isOverOwnUI = { _ in true }
        let cg = try XCTUnwrap(CGEvent(source: nil))
        cg.type = try XCTUnwrap(CGEventType(rawValue: 29))
        cg.setIntegerValueField(try XCTUnwrap(CGEventField(rawValue: 110)), value: 8)
        cg.setDoubleValueField(try XCTUnwrap(CGEventField(rawValue: 113)), value: 0.5)
        cg.setIntegerValueField(try XCTUnwrap(CGEventField(rawValue: 132)), value: 2)
        let height = try XCTUnwrap(NSScreen.screens.first).frame.height
        cg.location = CGPoint(x: 200, y: height - 150)
        let event = try XCTUnwrap(NSEvent(cgEvent: cg))
        try XCTSkipUnless(event.type == .magnify)
        capture.handleMonitoredEvent(event)
        XCTAssertEqual(packets(), [])
    }
}
