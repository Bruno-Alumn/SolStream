import AppKit
import XCTest
import SolStreamLogging
@testable import InputCapture
@testable import MediaSession
@testable import AgentChannel

/// A Mac set to one keyboard layout and a PC set to another: with a host that
/// says "scancodes" 2, a key typed in Desktop mode goes with the character
/// this Mac's layout made, so a Spanish Mac's Ñ is Ñ on a US PC.
final class KeyCharacterTests: XCTestCase {

    private var savedMode: Any?

    override func setUp() {
        super.setUp()
        savedMode = UserDefaults.solStream.object(forKey: "SolStream.pointerMode")
        InputCapture.pointerMode = .desktop
    }

    override func tearDown() {
        if let savedMode {
            UserDefaults.solStream.set(savedMode, forKey: "SolStream.pointerMode")
        } else {
            UserDefaults.solStream.removeObject(forKey: "SolStream.pointerMode")
        }
        super.tearDown()
    }

    func testWhichCharactersGoWithTheirKey() {
        XCTAssertEqual(InputCapture.characterToSend(characters: "ñ", flags: []), "ñ")
        XCTAssertEqual(InputCapture.characterToSend(characters: "Ñ", flags: [.shift]), "Ñ")
        XCTAssertEqual(InputCapture.characterToSend(characters: "=", flags: [.shift]), "=")
        // ⌥2 is the Spanish Mac's @; ⌥F is the PC's Alt+F.
        XCTAssertEqual(InputCapture.characterToSend(characters: "@", flags: [.option]), "@")
        XCTAssertNil(InputCapture.characterToSend(characters: "ƒ", flags: [.option]))
        XCTAssertEqual(InputCapture.characterToSend(characters: "}", flags: [.option]), "}")
        XCTAssertEqual(InputCapture.characterToSend(characters: "#", flags: [.option]), "#")
        XCTAssertEqual(InputCapture.characterToSend(characters: "€", flags: [.option]), "€")
        // A US Mac's ⌥ symbols and ⌥Space are the PC's Alt.
        XCTAssertNil(InputCapture.characterToSend(characters: "∂", flags: [.option]))
        XCTAssertNil(InputCapture.characterToSend(characters: "\u{A0}", flags: [.option]))
        XCTAssertNil(InputCapture.characterToSend(characters: "™", flags: [.option]))
        // Shortcuts, keys that are keys, the keypad and a plain space go by
        // position.
        XCTAssertNil(InputCapture.characterToSend(characters: "c", flags: [.command]))
        XCTAssertNil(InputCapture.characterToSend(characters: "c", flags: [.control]))
        XCTAssertNil(InputCapture.characterToSend(characters: "\r", flags: []))
        XCTAssertNil(InputCapture.characterToSend(characters: "\u{F702}", flags: [.function]))
        XCTAssertNil(InputCapture.characterToSend(characters: "1", flags: [.numericPad]))
        XCTAssertNil(InputCapture.characterToSend(characters: " ", flags: []))
        XCTAssertNil(InputCapture.characterToSend(characters: "", flags: []))
        // The accent a dead key makes before Space is a character.
        XCTAssertEqual(InputCapture.characterToSend(characters: "´", flags: []), "´")
        XCTAssertEqual(InputCapture.characterToSend(characters: "😀", flags: []), "😀")
        XCTAssertNil(InputCapture.characterToSend(characters: "´x", flags: []))
    }

    func testTheCharacterRidesAfterTheFourBytes() {
        let event = SMTInput.scanKey(code: 0x0027, pressed: true, modifiers: [], character: "ñ")
        XCTAssertEqual([UInt8](event), [SMTInput.Kind.keyScan.rawValue, 6, 0x00, 0x27, 1, 0, 0x00, 0xF1])
        let plain = SMTInput.scanKey(code: 0x0027, pressed: false, modifiers: [])
        XCTAssertEqual([UInt8](plain), [SMTInput.Kind.keyScan.rawValue, 4, 0x00, 0x27, 0, 0])
        // Still the same key to hold and let go of.
        XCTAssertEqual(SMTInput.holdTarget(of: event)?.target, SMTInput.holdTarget(of: plain)?.target)
    }

    func testTheHostsAnswerDecides() {
        XCTAssertFalse(AgentConnectionProbe.takes(["scancodes": 1]))
        XCTAssertTrue(AgentConnectionProbe.takes(["scancodes": 2]))
        XCTAssertFalse(AgentConnectionProbe.takes([:]))
    }

    // MARK: - Through the capture

    private func capture(characters: Bool,
                         letters: Bool = false) -> (InputCapture, () -> [[UInt8]]) {
        let capture = InputCapture()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let view = NSView(frame: window.contentLayoutRect)
        window.contentView = view
        capture.attach(to: view)
        capture.sendsScanCodes = true
        capture.sendsKeyCharacters = characters
        capture.sendsShortcutLetters = letters
        capture.keyboardIsISO = { _ in false }
        capture.enableCapture()
        var packets: [[UInt8]] = []
        capture.onInput = { data in
            let bytes = [UInt8](data)
            if bytes.first == SMTInput.Kind.keyScan.rawValue { packets.append(bytes) }
        }
        return (capture, { packets })
    }

    private func key(_ type: NSEvent.EventType, _ code: UInt16, _ characters: String,
                     ignoring: String? = nil, flags: NSEvent.ModifierFlags = [],
                     repeat isARepeat: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: 0, context: nil, characters: characters,
                         charactersIgnoringModifiers: ignoring ?? characters,
                         isARepeat: isARepeat, keyCode: code)!
    }

    /// The Ñ key, US ';' place: its press carries "ñ", its repeat too, and
    /// its release is the bare key.
    func testASpanishKeyGoesWithItsCharacter() {
        let (capture, packets) = capture(characters: true)
        defer { capture.disableCapture() }
        capture.handleKeyEvent(key(.keyDown, 0x29, "ñ"))
        capture.handleKeyEvent(key(.keyDown, 0x29, "ñ", repeat: true))
        capture.handleKeyEvent(key(.keyUp, 0x29, "ñ"))
        XCTAssertEqual(packets().count, 3)
        XCTAssertEqual(Array(packets()[0][2...]), [0x00, 0x27, 1, 0, 0x00, 0xF1])
        XCTAssertEqual(Array(packets()[1][2...]), [0x00, 0x27, 1, 0, 0x00, 0xF1])
        XCTAssertEqual(Array(packets()[2][2...]), [0x00, 0x27, 0, 0])
    }

    /// A host that predates it is sent the key alone, as before.
    func testAnOlderHostIsSentTheKeyAlone() {
        let (capture, packets) = capture(characters: false)
        defer { capture.disableCapture() }
        capture.keyTypes = { _, _ in ["ñ", "Ñ"] }
        capture.handleKeyEvent(key(.keyDown, 0x29, "ñ"))
        XCTAssertEqual(packets().map { $0.count }, [6])
    }

    /// In Gaming mode a key is a control, by position.
    func testGamingModeSendsKeysByPosition() {
        InputCapture.pointerMode = .gaming
        let (capture, packets) = capture(characters: true)
        defer { capture.disableCapture() }
        capture.keyTypes = { _, _ in ["ñ", "Ñ"] }
        capture.handleKeyEvent(key(.keyDown, 0x29, "ñ"))
        XCTAssertEqual(packets().map { $0.count }, [6])
    }

    /// ´ then e: nothing for the dead key, then é with the E key.
    func testADeadKeyIsComposedHere() {
        let (capture, packets) = capture(characters: true)
        defer { capture.disableCapture() }
        capture.handleKeyEvent(key(.keyDown, 0x21, "", ignoring: "´"))
        capture.handleKeyEvent(key(.keyUp, 0x21, "´"))
        XCTAssertTrue(packets().isEmpty, "the dead key went to the host")
        capture.handleKeyEvent(key(.keyDown, 0x0E, "é", ignoring: "e"))
        XCTAssertEqual(Array(packets().last![2...]), [0x00, 0x12, 1, 0, 0x00, 0xE9])
    }

    /// ⌥E, a dead key on a US Mac, is the PC's Alt+E: by position.
    func testAnOptionDeadKeyIsAlt() {
        let (capture, packets) = capture(characters: true)
        defer { capture.disableCapture() }
        capture.keyTypes = { _, _ in ["e", "E", "´"] }
        capture.handleKeyEvent(key(.keyDown, 0x0E, "", ignoring: "´", flags: [.option]))
        XCTAssertEqual(packets().last.map { Array($0[2...5]) }, [0x00, 0x12, 1, 0x04])
    }

    /// ´ then k: the two characters go as text.
    func testAnUncombinedAccentGoesAsText() {
        let capture = InputCapture()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let view = NSView(frame: window.contentLayoutRect)
        window.contentView = view
        capture.attach(to: view)
        capture.sendsScanCodes = true
        capture.sendsKeyCharacters = true
        capture.enableCapture()
        defer { capture.disableCapture() }
        var kinds: [UInt8] = []
        capture.onInput = { kinds.append([UInt8]($0)[0]) }
        capture.handleKeyEvent(key(.keyDown, 0x21, "", ignoring: "´"))
        capture.handleKeyEvent(key(.keyDown, 0x28, "´k", ignoring: "k"))
        XCTAssertEqual(kinds, [SMTInput.Kind.text.rawValue])
    }

    /// ^ then [ on a Spanish Mac, where [ is typed with ⌥: Alt is let go of
    /// on the PC first, or the two would be a menu's.
    func testAnUncombinedAccentTypedWithOptionGoesWithoutAlt() {
        let (capture, _) = capture(characters: true)
        defer { capture.disableCapture() }
        var sent: [String] = []
        capture.onInput = { data in
            let bytes = [UInt8](data)
            guard bytes[0] != SMTInput.Kind.text.rawValue else { return sent.append("text") }
            guard bytes[0] == SMTInput.Kind.keyScan.rawValue else { return }
            sent.append((bytes[4] != 0 ? "+" : "-") + String(bytes[3], radix: 16))
        }
        let option = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x20)
        capture.handleKeyEvent(NSEvent.keyEvent(
            with: .flagsChanged, location: .zero, modifierFlags: option, timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 0x3A)!)
        capture.handleKeyEvent(key(.keyDown, 0x21, "^[", ignoring: "[", flags: option))
        // Its release, too, leaves Alt up: it would come up with no key under it.
        capture.handleKeyEvent(key(.keyUp, 0x21, "[", flags: option))
        XCTAssertEqual(sent, ["+38", "-38", "text"])
    }

    /// ñ held across a restart of the stream goes on as ñ, not as the PC's
    /// own key there.
    func testAKeyHeldAcrossARestartKeepsItsCharacter() {
        InputCapture.hostCapsLock = [:]
        defer { InputCapture.hostCapsLock = [:] }
        let (capture, packets) = capture(characters: true)
        defer { capture.disableCapture() }
        capture.modifierFlagsNow = { [] }
        capture.isKeyPhysicallyDown = { $0 == 0x29 }
        capture.handleKeyEvent(key(.keyDown, 0x29, "ñ"))
        let before = packets()
        XCTAssertEqual(before.last?.suffix(2), [0x00, 0xF1])
        capture.inputBecameLive()
        // With Caps Lock's state in between, which every session starts with.
        XCTAssertEqual(packets().count, before.count + 3)
        XCTAssertEqual(packets().last, before.last)
    }

    /// ⌘C stays a shortcut by position, with no character, for a host that
    /// takes characters but not a shortcut's letter.
    func testShortcutsCarryNoCharacter() {
        let (capture, packets) = capture(characters: true)
        defer { capture.disableCapture() }
        capture.handleKeyEvent(key(.keyDown, 0x08, "c", flags: [.command]))
        XCTAssertEqual(packets().last.map { $0.count }, 6)
    }

    // MARK: - A shortcut's letter

    private let scan = SMTInput.Kind.keyScan.rawValue

    func testOnlyLevelThreeTakesAShortcutsLetter() {
        for level in 0...2 {
            XCTAssertFalse(AgentConnection.takesShortcutLetters(inReply: ["scancodes": level]))
        }
        XCTAssertFalse(AgentConnection.takesShortcutLetters(inReply: [:]))
        XCTAssertTrue(AgentConnection.takesShortcutLetters(inReply: ["scancodes": 3]))
        // Each level keeps the ones below it.
        XCTAssertTrue(AgentConnection.takesKeyCharacters(inReply: ["scancodes": 3]))
        XCTAssertTrue(AgentConnection.takesScanCodes(inReply: ["scancodes": 3]))
    }

    /// The one difference between a letter that names a key and a character
    /// to type is the modifiers byte's 0x20.
    func testTheLetterRidesWithItsBit() {
        XCTAssertEqual([UInt8](SMTInput.shortcutKey(code: 0x0010, letter: 0x61,
                                                    modifiers: [.control, .capsLock])),
                       [scan, 6, 0x00, 0x10, 1, 0x32, 0x00, 0x61])
    }

    /// A French Mac's ⌘A, at US Q's place, press, repeat and release, exactly
    /// as each level of host is sent it. Below 3 it is what it always was.
    func testAFrenchSelectAllAtEachLevel() {
        for level in 0...3 {
            let (capture, _) = capture(characters: level >= 2, letters: level >= 3)
            defer { capture.disableCapture() }
            capture.sendsScanCodes = level >= 1
            var sent: [[UInt8]] = []
            capture.onInput = { sent.append([UInt8]($0)) }
            let left = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | 0x08)
            capture.handleKeyEvent(key(.keyDown, 0x0C, "a", flags: left))
            capture.handleKeyEvent(key(.keyDown, 0x0C, "a", flags: left, repeat: true))
            capture.handleKeyEvent(key(.keyUp, 0x0C, "a", flags: left))
            let old = SMTInput.Kind.key.rawValue
            let expected: [[UInt8]]
            switch level {
            case 0:
                expected = [[old, 4, 0x00, 0xA2, 1, 0x02], [old, 4, 0x00, 0x51, 1, 0x02],
                            [old, 4, 0x00, 0x51, 1, 0x02], [old, 4, 0x00, 0x51, 0, 0x02]]
            case 1, 2:
                expected = [[scan, 4, 0x00, 0x1D, 1, 0x02], [scan, 4, 0x00, 0x10, 1, 0x02],
                            [scan, 4, 0x00, 0x10, 1, 0x02], [scan, 4, 0x00, 0x10, 0, 0x02]]
            default:
                expected = [[scan, 4, 0x00, 0x1D, 1, 0x02],
                            [scan, 6, 0x00, 0x10, 1, 0x22, 0x00, 0x61],
                            [scan, 6, 0x00, 0x10, 1, 0x22, 0x00, 0x61],
                            [scan, 4, 0x00, 0x10, 0, 0x02]]
            }
            XCTAssertEqual(sent, expected, "level \(level)")
        }
    }

    func testWhichShortcutsHaveALetter() {
        func letter(_ characters: String?, ignoring: String? = nil, _ flags: NSEvent.ModifierFlags,
                    command: String? = nil) -> String? {
            InputCapture.shortcutLetter(characters: characters, ignoringModifiers: ignoring,
                                        flags: flags, underCommand: { command })
                .map { String(UnicodeScalar($0)) }
        }
        XCTAssertEqual(letter("a", [.command]), "a")
        // Without its case, which goes as Shift, or is Caps Lock's.
        XCTAssertEqual(letter("Z", [.command, .shift]), "z")
        XCTAssertEqual(letter("A", [.command, .capsLock]), "a")
        // Under ⌃ the characters are a control code.
        XCTAssertEqual(letter("\u{01}", ignoring: "a", [.control]), "a")
        XCTAssertEqual(letter("\u{1A}", ignoring: "Z", [.control, .shift]), "z")
        // Under ⌥⌘ they are ⌥'s symbol.
        XCTAssertEqual(letter("ç", ignoring: "j", [.command, .option], command: "c"), "c")
        // Dvorak – QWERTY ⌘ and Russian: the letter ⌘ makes of the key.
        XCTAssertEqual(letter("c", ignoring: "j", [.command]), "c")
        XCTAssertEqual(letter("c", ignoring: "с", [.command]), "c")
        // A Russian key's own letter is Cyrillic: by position.
        XCTAssertNil(letter("\u{03}", ignoring: "с", [.control]))
        // Digits, punctuation, other letters and other keys: by position.
        for typed in ["1", "/", "-", "[", "`", "ñ", "é", "ı", "\r", "\t", " ", "\u{F702}", "", "ab"] {
            XCTAssertNil(letter(typed, [.command]), typed)
        }
        XCTAssertNil(letter(nil, [.command]))
        // Not a shortcut.
        XCTAssertNil(letter("a", ignoring: "a", []))
        XCTAssertNil(letter("å", ignoring: "a", [.option], command: "a"))
    }

    func testAShortcutOnADigitGoesByPosition() {
        let (capture, packets) = capture(characters: true, letters: true)
        defer { capture.disableCapture() }
        capture.handleKeyEvent(key(.keyDown, 0x12, "1", flags: [.command]))
        XCTAssertEqual(packets().last, [scan, 4, 0x00, 0x02, 1, 0x02])
    }

    /// A plainly typed letter still goes as a character, not as a key's name.
    func testATypedLetterIsStillACharacter() {
        let (capture, packets) = capture(characters: true, letters: true)
        defer { capture.disableCapture() }
        capture.handleKeyEvent(key(.keyDown, 0x0C, "a"))
        XCTAssertEqual(packets().last, [scan, 6, 0x00, 0x10, 1, 0x00, 0x00, 0x61])
    }

    /// In Gaming mode a shortcut is a control, by position.
    func testGamingModeSendsShortcutsByPosition() {
        InputCapture.pointerMode = .gaming
        let (capture, packets) = capture(characters: true, letters: true)
        defer { capture.disableCapture() }
        capture.handleKeyEvent(key(.keyDown, 0x0C, "a", flags: [.command]))
        XCTAssertEqual(packets().last, [scan, 4, 0x00, 0x10, 1, 0x02])
    }

    /// ⌘ let go of first, with no release for the letter: the key is still
    /// let go of, by the place its press named.
    func testAShortcutsLetterIsLetGoWithCommand() {
        let (capture, packets) = capture(characters: true, letters: true)
        defer { capture.disableCapture() }
        capture.isKeyPhysicallyDown = { _ in false }
        capture.handleKeyEvent(key(.keyDown, 0x0C, "a", flags: [.command]))
        capture.handleKeyEvent(NSEvent.keyEvent(
            with: .flagsChanged, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 0x37)!)
        XCTAssertTrue(packets().contains([scan, 4, 0x00, 0x10, 0, 0x00]))
    }

    /// Focus leaves mid-shortcut: the key and Control are both let go of.
    func testAShortcutsLetterIsLetGoWithFocus() {
        let (capture, packets) = capture(characters: true, letters: true)
        capture.handleKeyEvent(key(.keyDown, 0x0C, "a", flags: [.command]))
        capture.disableCapture()
        XCTAssertTrue(packets().contains([scan, 4, 0x00, 0x10, 0, 0x00]))
        XCTAssertTrue(packets().contains([scan, 4, 0x00, 0x1D, 0, 0x00]))
    }

    /// Held across a restart it is pressed as the same letter, and by position
    /// on a session whose host takes no letters.
    func testAShortcutHeldAcrossARestartKeepsItsLetter() {
        for letters in [true, false] {
            let (capture, packets) = capture(characters: true, letters: true)
            defer { capture.disableCapture() }
            capture.isKeyPhysicallyDown = { $0 == 0x0C }
            capture.modifierFlagsNow = { [.command] }
            capture.handleKeyEvent(key(.keyDown, 0x0C, "a", flags: [.command]))
            capture.sendsShortcutLetters = letters
            capture.inputBecameLive()
            let place: [UInt8] = [scan, 4, 0x00, 0x10, 1, 0x02]
            let named: [UInt8] = [scan, 6, 0x00, 0x10, 1, 0x22, 0x00, 0x61]
            XCTAssertEqual(packets().last, letters ? named : place)
            capture.handleKeyEvent(key(.keyDown, 0x0C, "a", flags: [.command], repeat: true))
            XCTAssertEqual(packets().last, letters ? named : place)
        }
    }
}

/// `AgentConnection.takesKeyCharacters` without reaching into the module's
/// internals from every test.
private enum AgentConnectionProbe {
    static func takes(_ reply: [String: Any]) -> Bool {
        AgentConnection.takesKeyCharacters(inReply: reply)
    }
}
