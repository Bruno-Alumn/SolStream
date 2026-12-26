import AppKit
import XCTest
@testable import InputCapture
@testable import MediaSession

/// Which keys go to the Mac's input method and which to the PC, with real
/// `NSEvent`s through the capture and a stand-in input method.
final class InputMethodRoutingTests: XCTestCase {
    private final class Rig {
        let capture = InputCapture()
        private let window: NSWindow
        /// Everything sent to the PC in order: "+11" a key pressed, "-11" let
        /// go of, "b+" a button, "text" for typed text.
        private(set) var sent: [String] = []
        /// Key codes sent to the PC, pressed or not.
        private(set) var toPC: [(code: UInt16, pressed: Bool)] = []
        /// Key codes the input method was handed.
        private(set) var toInputMethod: [UInt16] = []
        var selected = true
        var composing = false
        /// What the stand-in answers: taken, or passed on.
        var takes = true

        init() {
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
            let view = NSView(frame: window.contentLayoutRect)
            window.contentView = view
            capture.attach(to: view)
            capture.sendsScanCodes = false
            capture.keyboardIsISO = { _ in false }
            capture.enableCapture()
            capture.inputMethodIsSelected = { [unowned self] in self.selected }
            capture.inputMethodComposing = { [unowned self] in self.composing }
            capture.inputMethodHandles = { [unowned self] event in
                self.toInputMethod.append(event.keyCode)
                return self.takes
            }
            capture.onInput = { [weak self] data in
                let bytes = [UInt8](data)
                self?.record(bytes)
                guard bytes.count >= 6, bytes[0] == SMTInput.Kind.key.rawValue else { return }
                self?.toPC.append((code: UInt16(bytes[2]) << 8 | UInt16(bytes[3]),
                                   pressed: bytes[4] != 0))
            }
        }

        private func record(_ bytes: [UInt8]) {
            switch bytes[0] {
            case SMTInput.Kind.key.rawValue:
                sent.append((bytes[4] != 0 ? "+" : "-") + String(bytes[3], radix: 16))
            case SMTInput.Kind.button.rawValue:
                sent.append("button")
            case SMTInput.Kind.text.rawValue:
                sent.append("text")
            default:
                break
            }
        }

        /// The stand-in composes a word, and settling it types it.
        func compose(korean: Bool = true) {
            composing = true
            capture.inputMethodIsKorean = { korean }
            capture.settlesComposition = { [unowned self] in
                self.composing = false
                self.capture.sendText("한")
            }
        }

        func click(_ flags: NSEvent.ModifierFlags = []) {
            capture.handleMouseEvent(NSEvent.mouseEvent(
                with: .leftMouseDown, location: NSPoint(x: 50, y: 50), modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1)!)
        }

        func press(_ keyCode: UInt16, _ characters: String, flags: NSEvent.ModifierFlags = []) {
            key(.keyDown, keyCode, characters, flags)
            key(.keyUp, keyCode, characters, flags)
        }

        func key(_ type: NSEvent.EventType, _ keyCode: UInt16, _ characters: String,
                 _ flags: NSEvent.ModifierFlags = []) {
            let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                         timestamp: 0, windowNumber: 0, context: nil,
                                         characters: characters,
                                         charactersIgnoringModifiers: characters,
                                         isARepeat: false, keyCode: keyCode)!
            capture.handleKeyEvent(event)
        }
    }

    private let kKey: UInt16 = 0x28, returnKey: UInt16 = 0x24, spaceKey: UInt16 = 0x31

    // Gaming mode, where nothing goes to an input method, is what a test run
    // that was killed can leave behind.
    override func setUp() {
        super.setUp()
        InputCapture.pointerMode = .desktop
    }

    func testWithNoInputMethodSelectedKeysGoToThePC() {
        let rig = Rig()
        rig.selected = false
        rig.press(kKey, "k")
        XCTAssertEqual(rig.toInputMethod, [])
        XCTAssertEqual(rig.toPC.map(\.pressed), [true, false])
    }

    /// ⌃⌘G in the middle of a word: in gaming mode the keys go past the input
    /// method, and what was composed was typed after them, or never.
    /// In a dialog as well, which has no gaming mode for the mouse.
    func testGoingToGamingModeTypesTheWordFirst() {
        for dialog in [false, true] {
            InputCapture.pointerMode = .desktop
            let rig = Rig()
            rig.capture.allowsPointerCapture = !dialog
            rig.compose()
            InputCapture.pointerMode = .gaming
            rig.press(kKey, "k")
            XCTAssertEqual(rig.sent, ["text", "+4b", "-4b"], "dialog \(dialog)")
        }
    }

    func testATypingKeyAndItsReleaseGoToTheInputMethod() {
        let rig = Rig()
        rig.press(kKey, "k")
        XCTAssertEqual(rig.toInputMethod, [kKey])
        XCTAssertTrue(rig.toPC.isEmpty, "the PC got a key the input method had")
    }

    func testReturnWithNothingComposedIsThePCs() {
        let rig = Rig()
        rig.press(returnKey, "\r")
        XCTAssertEqual(rig.toInputMethod, [])
        XCTAssertEqual(rig.toPC.count, 2)
    }

    func testReturnWhileComposingSettlesTheWord() {
        let rig = Rig()
        rig.composing = true
        rig.press(returnKey, "\r")
        XCTAssertEqual(rig.toInputMethod, [returnKey])
        XCTAssertTrue(rig.toPC.isEmpty)
    }

    /// Korean's Return after a syllable: settled, then passed on.
    func testAKeyTheInputMethodPassesOnGoesToThePC() {
        let rig = Rig()
        rig.composing = true
        rig.takes = false
        rig.press(returnKey, "\r")
        XCTAssertEqual(rig.toInputMethod, [returnKey])
        XCTAssertEqual(rig.toPC.map(\.pressed), [true, false])
    }

    func testOptionChordsAreTheAltOfThePC() {
        let rig = Rig()
        rig.press(0x03, "ƒ", flags: .option)
        XCTAssertEqual(rig.toInputMethod, [])
        XCTAssertFalse(rig.toPC.isEmpty)
    }

    func testSpaceWithNothingComposedIsTheSpaceKey() {
        let rig = Rig()
        rig.press(spaceKey, " ")
        XCTAssertEqual(rig.toInputMethod, [])
        XCTAssertEqual(rig.toPC.count, 2)
        rig.composing = true
        rig.press(spaceKey, " ")
        XCTAssertEqual(rig.toInputMethod, [spaceKey], "while composing, Space picks a candidate")
    }

    /// A key already down on the PC is let go of there, whatever is
    /// selected by the time it comes up.
    func testAKeyHeldOnThePCIsReleasedThereAfterSwitching() {
        let rig = Rig()
        rig.selected = false
        rig.key(.keyDown, kKey, "k")
        rig.selected = true
        rig.key(.keyUp, kKey, "k")
        XCTAssertEqual(rig.toInputMethod, [])
        XCTAssertEqual(rig.toPC.map(\.pressed), [true, false])
    }

    // MARK: - A word not settled on yet

    /// ⌘Return sends the message: with the syllable still being composed, and
    /// that typed with Ctrl up, under which it is no text on the PC.
    func testAShortcutComesAfterTheWordBeingComposed() {
        for (flag, hostKey) in [(NSEvent.ModifierFlags.command.rawValue | 0x8, "a2"),
                                (NSEvent.ModifierFlags.control.rawValue | 0x1, "a2"),
                                (NSEvent.ModifierFlags.option.rawValue | 0x20, "a4")] {
            let rig = Rig()
            rig.compose()
            let flags = NSEvent.ModifierFlags(rawValue: flag)
            rig.key(.keyDown, returnKey, "\r", flags)
            XCTAssertFalse(rig.composing)
            XCTAssertEqual(rig.sent.filter { $0 != "+e8" && $0 != "-e8" },
                           ["text", "+" + hostKey, "+d"])
            rig.capture.disableCapture()
        }
    }

    /// The modifier is down on the PC before the key is, as when typed.
    func testTheShortcutsModifierIsLiftedForTheWord() {
        let rig = Rig()
        rig.compose()
        defer { rig.capture.disableCapture() }
        let command = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | 0x8)
        rig.click(command)
        XCTAssertEqual(rig.sent, ["text", "+a2", "button"])
        rig.compose()
        rig.key(.keyDown, returnKey, "\r", command)
        XCTAssertEqual(rig.sent, ["text", "+a2", "button", "-a2", "text", "+a2", "+d"])
    }

    /// A click moves the caret: the word goes in where it was being typed.
    func testAClickComesAfterTheWordBeingComposed() {
        let rig = Rig()
        rig.compose()
        defer { rig.capture.disableCapture() }
        rig.click()
        XCTAssertEqual(rig.sent, ["text", "button"])
        XCTAssertFalse(rig.composing)
    }

    func testAKoreanSyllableIsTypedWhenTheAppIsLeft() {
        let rig = Rig()
        rig.compose()
        defer { rig.capture.disableCapture() }
        rig.capture.modifierFlagsNow = { [] }
        rig.capture.appIsLeaving()
        XCTAssertEqual(rig.sent, ["text"])
    }

    /// ⌃ and ⌥ chords are the PC's, dead keys too: handed to an input method
    /// that had no use for them, the word was lost and ⌃C came back as Return.
    func testNoShortcutGoesToTheInputMethodWhileComposing() {
        for (code, characters, flags) in [
            (UInt16(0x08), "\u{3}", NSEvent.ModifierFlags.control.rawValue | 0x1),
            (0x24, "\r", NSEvent.ModifierFlags.option.rawValue | 0x20),
            (0x0E, "", NSEvent.ModifierFlags.option.rawValue | 0x20),
        ] {
            let rig = Rig()
            rig.compose(korean: false)
            rig.key(.keyDown, code, characters, NSEvent.ModifierFlags(rawValue: flags))
            XCTAssertEqual(rig.toInputMethod, [])
            XCTAssertEqual(rig.sent.first, "text")
            XCTAssertEqual(rig.sent.count, 3, "the shortcut was lost: \(rig.sent)")
            rig.capture.disableCapture()
        }
    }

    /// ⌃K writes a Japanese word in katakana, and neither the K nor its
    /// release is the PC's; the word is still being composed.
    func testAConversionKeyIsTheJapaneseInputMethods() {
        let control = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.control.rawValue | 0x1)
        for (code, characters) in [(UInt16(0x26), "j"), (0x28, "k"), (0x25, "l"), (0x29, ";"), (0x27, "'")] {
            let rig = Rig()
            defer { rig.capture.disableCapture() }
            rig.compose(korean: false)
            rig.capture.inputMethodIsJapanese = { true }
            var offered: [UInt16] = []
            rig.capture.inputMethodConverts = { offered.append($0.keyCode); return true }
            rig.press(code, characters, flags: control)
            XCTAssertEqual(offered, [code])
            XCTAssertEqual(rig.sent, [], "\(characters)")
            XCTAssertTrue(rig.composing)
        }
    }

    /// One it has no use for is the PC's shortcut after the word, as every
    /// other chord is without being offered: ⌃C, ⌃⇧K, ⌘K, and ⌃K in Korean.
    func testOnlyAConversionKeyIsOfferedAndMayBeRefused() {
        let control = NSEvent.ModifierFlags.control.rawValue | 0x1
        for (code, characters, flags, japanese, offers) in [
            (UInt16(0x28), "k", control, true, 1),
            (0x28, "k", control, false, 0),
            (0x08, "c", control, true, 0),
            (0x28, "K", control | NSEvent.ModifierFlags.shift.rawValue | 0x2, true, 0),
            (0x28, "k", NSEvent.ModifierFlags.command.rawValue | 0x8, true, 0),
        ] {
            let rig = Rig()
            defer { rig.capture.disableCapture() }
            rig.compose(korean: !japanese)
            rig.capture.inputMethodIsJapanese = { japanese }
            var offered = 0
            rig.capture.inputMethodConverts = { _ in offered += 1; return false }
            rig.key(.keyDown, code, characters, NSEvent.ModifierFlags(rawValue: flags))
            XCTAssertEqual(offered, offers)
            XCTAssertEqual(rig.sent.filter { $0 == "text" }, ["text"], "the word was lost or typed twice")
            XCTAssertEqual(rig.sent.last, "+" + (characters == "c" ? "43" : "4b"))
            XCTAssertFalse(rig.composing)
        }
    }

    /// Nothing composed, or in a game: ⌃K is Ctrl+K.
    func testAConversionKeyWithNothingToConvertIsThePCs() {
        let rig = Rig()
        defer { rig.capture.disableCapture() }
        rig.capture.inputMethodIsJapanese = { true }
        rig.capture.inputMethodConverts = { _ in XCTFail("offered"); return true }
        rig.key(.keyDown, kKey, "k", NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.control.rawValue | 0x1))
        XCTAssertEqual(rig.sent.last, "+4b")
    }

    /// Ctrl let go of for the word with Shift held is no Ctrl+Shift alone,
    /// which switches the PC's keyboard layout.
    func testLiftingCtrlUnderShiftIsNotATap() {
        let rig = Rig()
        defer { rig.capture.disableCapture() }
        let flags = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags([.command, .shift]).rawValue
                                          | 0x8 | 0x2)
        rig.click(flags)
        let before = rig.sent.count
        rig.compose()
        rig.key(.keyDown, 0x06, "z", flags)
        XCTAssertEqual(Array(rig.sent[before...]), ["+e8", "-e8", "-a2", "text", "+a2", "+5a"])
    }

    /// Edit › Paste chosen with the mouse, and a swipe back.
    func testTheEditMenuComesAfterTheWordBeingComposed() {
        let rig = Rig()
        rig.compose()
        defer { rig.capture.disableCapture() }
        rig.capture.modifierFlagsNow = { [] }
        rig.capture.send(.paste)
        XCTAssertEqual(rig.sent, ["text", "+a2", "+56", "-56", "-a2"])
    }

    /// Half a Japanese or Chinese word is no word.
    func testAnotherLanguagesHalfWordIsNotTypedWhenTheAppIsLeft() {
        let rig = Rig()
        rig.compose(korean: false)
        defer { rig.capture.disableCapture() }
        rig.capture.appIsLeaving()
        XCTAssertEqual(rig.sent, [])
    }
}
