import AppKit
import Carbon.HIToolbox
import XCTest
import SolStreamLogging
@testable import InputCapture
@testable import MediaSession

/// What the hand does between two keys, and a key that types more than one
/// character: what reaches the PC, in packets.
final class InputBetweenKeysTests: XCTestCase {
    private var savedMode: Any?
    private var window: NSWindow!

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
                          _ type: NSEvent.EventType = .keyDown, isRepeat: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: 0, context: nil, characters: characters,
                         charactersIgnoringModifiers: ignoring, isARepeat: isRepeat, keyCode: code)!
    }

    /// Answers for the layout with one of macOS's own, whatever this Mac has.
    private func use(_ name: String, in capture: InputCapture) throws {
        let mac = try XCTUnwrap(MacLayout.installed("com.apple.keylayout." + name, keyboardType: 41))
        capture.keyTypes = { code, _ in mac.characters(code) }
        capture.pressAlone = {
            mac.press($0.keyCode, InputCapture.layoutModifiers($0.modifierFlags))
        }
        capture.pressAfter = {
            mac.press($0.keyCode, InputCapture.layoutModifiers($0.modifierFlags), after: $1)
        }
        capture.isOptionSymbolKey = {
            mac.symbolOfOptionDeadKey($0.keyCode, shift: $0.modifierFlags.contains(.shift)) != nil
        }
        capture.isOptionLetter = { character, _ in mac.isOptionLetter(character) }
    }

    private let option = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x20)

    /// The one press among packets: its scan code, modifiers and character.
    private func press(_ mac: UInt16, _ flags: NSEvent.ModifierFlags = [], _ character: String = "") -> [UInt8] {
        let scan = InputCapture.hostKey(forMacKey: mac, isISO: false)!.scanCode
        let units = character.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
        return [8, UInt8(4 + units.count), UInt8(scan >> 8), UInt8(scan & 0xFF), 1,
                UInt8(InputCapture.modifiers(from: flags).rawValue)] + units
    }

    private func text(_ packets: [[UInt8]]) -> String {
        packets.filter { $0[0] == SMTInput.Kind.text.rawValue }.map { packet in
            String(utf16CodeUnits: stride(from: 2, to: packet.count, by: 2).map {
                UInt16(packet[$0]) << 8 | UInt16(packet[$0 + 1])
            }, count: (packet.count - 2) / 2)
        }.joined()
    }

    // US Mac: ⌥N is Alt+N; the P after it is a P, not "˜p".
    func testTheKeyAfterAnOptionDeadKeySentAsAltCarriesNoAccent() throws {
        for (dead, accent, next, composed, plain, flags) in
            [(UInt16(0x2D), "˜", UInt16(0x23), "˜p", "p", NSEvent.ModifierFlags()),
             (0x0E, "´", 0x0E, "é", "e", []), (0x0E, "´", 0x0E, "É", "E", .capsLock)] {
            for knowsLayout in [true, false] {
                let (capture, packets) = rig()
                defer { capture.disableCapture() }
                try use("US", in: capture)
                if !knowsLayout { capture.pressAlone = { _ in nil } }
                capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", option, .flagsChanged))
                capture.handleKeyEvent(keyEvent(dead, "", ignoring: accent, option))
                capture.handleKeyEvent(keyEvent(dead, accent, ignoring: accent, option, .keyUp))
                capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", [], .flagsChanged))
                let before = packets().count
                capture.handleKeyEvent(keyEvent(next, composed, ignoring: plain.lowercased(), flags))
                XCTAssertEqual(Array(packets()[before...]), [press(next, flags, plain)])
            }
        }
    }

    /// With ⌥ still held, or held again: a German Mac's ⌥L is '@', and a US
    /// Mac's ⌥- is the PC's Alt+-.
    func testTheOptionKeyAfterAnOptionDeadKeyIsItself() throws {
        for (layout, dead, accent, next, composed, ignoring, sent) in
            [("German", UInt16(0x20), "¨", UInt16(0x25), "¨@", "l", "@"),
             ("US", 0x0E, "´", 0x1B, "´–", "-", "")] {
            let (capture, packets) = rig()
            defer { capture.disableCapture() }
            try use(layout, in: capture)
            capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", option, .flagsChanged))
            capture.handleKeyEvent(keyEvent(dead, "", ignoring: accent, option))
            capture.handleKeyEvent(keyEvent(dead, accent, ignoring: accent, option, .keyUp))
            capture.handleKeyEvent(keyEvent(next, composed, ignoring: ignoring, option))
            XCTAssertEqual(packets().last, press(next, option, sent), layout)
            XCTAssertEqual(text(packets()), "")
        }
    }

    /// Two in a row: the second types the first one's accent on this Mac.
    func testTwoOptionDeadKeysLeaveNoAccent() throws {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        try use("US", in: capture)
        capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", option, .flagsChanged))
        capture.handleKeyEvent(keyEvent(0x0E, "", ignoring: "´", option))
        capture.handleKeyEvent(keyEvent(0x0E, "´", ignoring: "´", option, .keyUp))
        capture.handleKeyEvent(keyEvent(0x20, "´", ignoring: "¨", option))
        XCTAssertEqual(packets().last, press(0x20, option))
        capture.handleKeyEvent(keyEvent(0x20, "¨", ignoring: "¨", option, .keyUp))
        capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", [], .flagsChanged))
        capture.handleKeyEvent(keyEvent(0x00, "ä", ignoring: "a"))
        XCTAssertEqual(packets().last, press(0x00, [], "a"))
    }

    /// Presses one key after another as macOS would say them, each with the
    /// accent on it that the ones before it left.
    private func type(_ keys: [(UInt16, NSEvent.ModifierFlags)], on name: String,
                      in capture: InputCapture, repeats: [Int] = []) throws {
        try use(name, in: capture)
        let mac = try XCTUnwrap(MacLayout.installed("com.apple.keylayout." + name, keyboardType: 41))
        var state: UInt32 = 0
        for (index, (code, flags)) in keys.enumerated() {
            let modifiers = InputCapture.layoutModifiers(flags)
            let plain = mac.character(code, modifiers & shiftKey)
            for time in 0...(index < repeats.count ? repeats[index] : 0) {
                let pressed = mac.press(code, modifiers, after: state)
                state = pressed.state
                capture.handleKeyEvent(keyEvent(code, pressed.types, ignoring: plain, flags,
                                                isRepeat: time > 0))
            }
            capture.handleKeyEvent(keyEvent(code, plain, ignoring: plain, flags, .keyUp))
        }
    }

    /// The presses and the text among packets, in order: a character as it is,
    /// another key as its scan code.
    private func typed(_ packets: [[UInt8]]) -> String {
        packets.map { packet in
            if packet[0] == SMTInput.Kind.text.rawValue { return text([packet]) }
            guard packet[0] == SMTInput.Kind.keyScan.rawValue, packet[4] == 1,
                  ![0x1D, 0x2A, 0x36, 0x38].contains(packet[3]) else { return "" }
            guard packet.count > 6 else { return String(format: "<%@%02X>", packet[5] & 4 != 0 ? "Alt " : "", packet[3]) }
            return String(utf16CodeUnits: [UInt16(packet[6]) << 8 | UInt16(packet[7])], count: 1)
        }.joined()
    }

    /// Dead keys and what follows them, on layouts that differ in what is left.
    func testAnAccentIsTypedOrTakenBackAsTheLayoutHasIt() throws {
        let none = NSEvent.ModifierFlags()
        let cases: [(String, [(UInt16, NSEvent.ModifierFlags)], String)] = [
            // ~ ~ is one ' on a Brazilian Mac and nothing waits, so Delete
            // deletes; on a US International one another does.
            ("Brazilian-ABNT2", [(0x27, none), (0x27, none), (0x33, none)], "'<0E>"),
            ("USInternational-PC", [(0x27, none), (0x27, none), (0x33, none)], "'"),
            // An ⌥ dead key that is Alt there, and one that waits here.
            ("German", [(0x20, option), (0x18, none), (0x0E, none)], "<Alt 16>é"),
            ("German", [(0x20, option), (0x2D, option), (0x31, none)], "<Alt 16>~"),
            // The first accent is typed, and the second waits.
            ("Spanish-ISO", [(0x27, none), (0x29, option), (0x31, none)], "´~"),
            // A quote, and then a new line; or none after all.
            ("USInternational-PC", [(0x27, none), (0x24, none)], "'<1C>"),
            ("USInternational-PC", [(0x27, none), (0x30, none), (0x00, none)], "'<0F>a"),
            ("USInternational-PC", [(0x27, none), (0x7B, none)], "'<4B>"),
            ("USInternational-PC", [(0x27, none), (0x35, none)], "<01>"),
        ]
        for (layout, keys, expected) in cases {
            let (capture, packets) = rig()
            defer { capture.disableCapture() }
            try type(keys, on: layout, in: capture)
            XCTAssertEqual(typed(packets()), expected, "\(layout) \(keys.map(\.0)) \(packets())")
        }
    }

    /// A key held down, a dead one or the one after it, types here what it
    /// types on this Mac.
    func testAKeyHeldAroundAnAccentRepeatsItself() throws {
        let none = NSEvent.ModifierFlags(), shift = NSEvent.ModifierFlags(rawValue: shiftBits)
        let cases: [(String, [(UInt16, NSEvent.ModifierFlags)], [Int], String)] = [
            // ⌥N is Alt there, however long: no accent for the O.
            ("US", [(0x2D, option), (0x1F, none)], [1], "<Alt 31><Alt 31>o"),
            ("US", [(0x2D, option), (0x1F, none)], [2], "<Alt 31><Alt 31><Alt 31>o"),
            // The accent is on the first of them.
            ("Spanish-ISO", [(0x27, none), (0x0E, none)], [0, 2], "éee"),
            ("Spanish-ISO", [(0x27, none), (0x0E, none)], [2, 0], "´´é"),
            ("Brazilian-ABNT2", [(0x27, none), (0x00, none)], [1], "'a"),
            ("German", [(0x2D, option), (0x31, none)], [1], "~~"),
            // It alone, and then spaces.
            ("Spanish-ISO", [(0x27, none), (0x31, none)], [0, 2], "´  "),
            // With ⌥ held on: no-break spaces are spaces, and ¨ is one by then.
            ("German", [(0x2D, option), (0x31, option)], [0, 2], "~  "),
            ("German", [(0x2D, option), (0x20, option)], [0, 2], "~¨¨"),
            // Dead, typed twice, and dead again.
            ("Brazilian-ABNT2", [(0x16, shift), (0x16, shift)], [2, 1], "^^"),
        ]
        for (layout, keys, repeats, expected) in cases {
            let (capture, packets) = rig()
            defer { capture.disableCapture() }
            try type(keys, on: layout, in: capture, repeats: repeats)
            XCTAssertEqual(typed(packets()), expected, "\(layout) \(keys.map(\.0)) \(repeats) \(packets())")
        }
    }

    /// ° held on a German Mac, and Shift let go of: the key is ^ now, which
    /// waits.
    func testAKeyThatBecomesDeadWhileHeldTypesNothingMore() throws {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        try use("German", in: capture)
        let shift = NSEvent.ModifierFlags(rawValue: shiftBits)
        capture.handleKeyEvent(keyEvent(0x0A, "°", ignoring: "°", shift))
        capture.handleKeyEvent(keyEvent(0x0A, "", ignoring: "^", isRepeat: true))
        capture.handleKeyEvent(keyEvent(0x0A, "^", ignoring: "^", [], .keyUp))
        capture.handleKeyEvent(keyEvent(0x00, "â", ignoring: "a"))
        XCTAssertEqual(typed(packets()), "°â", "\(packets())")
    }

    /// Pressed while typing and held on into a game, with ⌥ meanwhile: Alt has
    /// the key under it, and is no tap of its own.
    func testOptionOverAKeyHeldIntoAGameIsNoTapOfAlt() throws {
        for repeats in 2...4 {
            let mac = try XCTUnwrap(MacLayout.installed("com.apple.keylayout.US", keyboardType: 41))
            InputCapture.pointerMode = .desktop
            let (capture, packets) = rig()
            defer { capture.disableCapture() }
            try use("US", in: capture)
            capture.handleKeyEvent(keyEvent(0x0E, "e", ignoring: "e"))
            InputCapture.pointerMode = .gaming
            capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", option, .flagsChanged))
            var state: UInt32 = 0
            for _ in 0..<repeats {
                let press = mac.press(0x0E, optionKey, after: state)
                state = press.state
                capture.handleKeyEvent(keyEvent(0x0E, press.types, ignoring: "e", option, isRepeat: true))
            }
            capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", [], .flagsChanged))
            let alt = packets().indices.filter {
                packets()[$0][0] == SMTInput.Kind.keyScan.rawValue && packets()[$0][3] == 0x38
            }
            XCTAssertEqual(alt.count, 2, "\(packets())")
            guard alt.count == 2 else { continue }
            XCTAssertGreaterThan(alt[1] - alt[0], 1, "\(repeats) repeats: \(packets())")
        }
    }

    /// ⌘C held, a program's key without ⌘, and both let go of where this window
    /// hears nothing: C comes up at the next key.
    func testAChordLetGoOfElsewhereAfterAProgramsKeyComesUpAtTheNextKey() throws {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        let command = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | 0x8)
        var down: Set<UInt16> = [0x08], flags = command
        capture.isKeyPhysicallyDown = { down.contains($0) }
        capture.modifierFlagsNow = { flags }
        capture.handleKeyEvent(keyEvent(0x37, "", ignoring: "", command, .flagsChanged))
        capture.handleKeyEvent(keyEvent(0x08, "c", ignoring: "c", command))
        capture.handleKeyEvent(keyEvent(0x23, "p", ignoring: "p"))
        capture.handleKeyEvent(keyEvent(0x23, "p", ignoring: "p", [], .keyUp))
        (down, flags) = ([0x07], [])
        capture.handleKeyEvent(keyEvent(0x07, "x", ignoring: "x"))
        let last = packets().last { $0[0] == SMTInput.Kind.keyScan.rawValue && $0[3] == 0x2E }
        XCTAssertEqual(last?[4], 0, "\(packets())")
    }

    /// Held on into a game a key goes by its place: as the character it was,
    /// the PC lifts Shift for it at every repeat.
    func testAKeyHeldIntoAGameRepeatsByPosition() throws {
        let shift = NSEvent.ModifierFlags(rawValue: shiftBits)
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        try use("US", in: capture)
        capture.handleKeyEvent(keyEvent(0x0D, "w", ignoring: "w"))
        XCTAssertEqual(packets(), [press(0x0D, [], "w")], "precondition")
        InputCapture.pointerMode = .gaming
        capture.handleKeyEvent(keyEvent(0x38, "", ignoring: "", shift, .flagsChanged))
        let before = packets().count
        for _ in 0..<2 {
            capture.handleKeyEvent(keyEvent(0x0D, "W", ignoring: "W", shift, isRepeat: true))
        }
        XCTAssertEqual(Array(packets()[before...]), [press(0x0D, shift), press(0x0D, shift)])
    }

    /// A program's key while ⌘ is held here, which macOS does not say is down:
    /// it stays down until the program lets go of it, and comes up once.
    func testAProgramsKeyUnderAHeldCommandComesUpOnce() throws {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        let command = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | 0x8)
        capture.isKeyPhysicallyDown = { $0 == 0x08 }
        capture.modifierFlagsNow = { command }
        capture.handleKeyEvent(keyEvent(0x37, "", ignoring: "", command, .flagsChanged))
        capture.handleKeyEvent(keyEvent(0x08, "c", ignoring: "c", command))
        capture.handleKeyEvent(keyEvent(0x23, "p", ignoring: "p"))
        capture.handleKeyEvent(keyEvent(0x23, "p", ignoring: "p", isRepeat: true))
        capture.handleKeyEvent(keyEvent(0x23, "p", ignoring: "p", [], .keyUp))
        let scan = UInt8(try XCTUnwrap(InputCapture.hostKey(forMacKey: 0x23, isISO: false)).scanCode)
        let sent = packets().filter { $0[0] == SMTInput.Kind.keyScan.rawValue && $0[3] == scan }
        XCTAssertEqual(sent.map { $0[4] }, [1, 1, 0], "\(packets())")
    }

    /// Three dead keys, two of them held: Delete still takes back only the
    /// accent that waits.
    func testDeleteAfterThreeHeldDeadKeysTakesTheAccentAlone() throws {
        let shift = NSEvent.ModifierFlags(rawValue: shiftBits)
        let mac = try XCTUnwrap(MacLayout.installed("com.apple.keylayout.USInternational-PC", keyboardType: 41))
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        try use("USInternational-PC", in: capture)
        var state: UInt32 = 0, waits = false
        for (code, flags, presses) in [(UInt16(0x16), shift, 1), (0x0E, option, 2), (0x16, shift, 2)] {
            let modifiers = InputCapture.layoutModifiers(flags)
            for index in 0..<presses {
                let press = mac.press(code, modifiers, after: state)
                (state, waits) = (press.state, press.accentWaits)
                capture.handleKeyEvent(keyEvent(code, press.types, ignoring: mac.character(code, modifiers),
                                                flags, isRepeat: index > 0))
            }
            capture.handleKeyEvent(keyEvent(code, "x", ignoring: "x", flags, .keyUp))
        }
        XCTAssertTrue(waits, "precondition")
        let sent = packets().count
        capture.handleKeyEvent(keyEvent(0x33, "\u{7F}", ignoring: "\u{7F}"))
        XCTAssertEqual(typed(Array(packets()[sent...])), "")
    }

    /// Held, a key can type its accent for good, with nothing left waiting:
    /// Delete is then the PC's.
    func testDeleteAfterAHeldKeyThatTypedItsAccentGoesToThePC() throws {
        let shift = NSEvent.ModifierFlags(rawValue: shiftBits)
        // The layout, a dead key before, the key held with its modifiers at each event.
        let cases: [(String, [(UInt16, NSEvent.ModifierFlags)], UInt16, [NSEvent.ModifierFlags])] = [
            ("NewZealand", [], 0x32, [shift, [], []]),
            ("Brazilian-ABNT2", [(0x21, [])], 0x16, [shift, shift]),
            ("Brazilian-ABNT2", [(0x16, shift)], 0x27, [[], []]),
        ]
        for (layout, before, code, holds) in cases {
            let mac = try XCTUnwrap(MacLayout.installed("com.apple.keylayout." + layout, keyboardType: 41))
            let (capture, packets) = rig()
            defer { capture.disableCapture() }
            try use(layout, in: capture)
            var state: UInt32 = 0, waits = false, onMac = ""
            func press(_ code: UInt16, _ flags: NSEvent.ModifierFlags, again: Bool) {
                let modifiers = InputCapture.layoutModifiers(flags)
                let press = mac.press(code, modifiers, after: state)
                (state, waits) = (press.state, press.accentWaits)
                onMac += press.types
                capture.handleKeyEvent(keyEvent(code, press.types, ignoring: mac.character(code, modifiers),
                                                flags, isRepeat: again))
            }
            for (code, flags) in before {
                press(code, flags, again: false)
                capture.handleKeyEvent(keyEvent(code, "x", ignoring: "x", flags, .keyUp))
            }
            for (index, flags) in holds.enumerated() { press(code, flags, again: index > 0) }
            capture.handleKeyEvent(keyEvent(code, "x", ignoring: "x", [], .keyUp))
            XCTAssertFalse(waits, "\(layout): nothing waits on the Mac, which shows \(onMac)")
            let sent = packets().count
            capture.handleKeyEvent(keyEvent(0x33, "\u{7F}", ignoring: "\u{7F}"))
            XCTAssertEqual(typed(Array(packets()[sent...])), "<0E>", "\(layout), after \(onMac)")
        }
    }

    /// The same, held on: ^ is typed and another waits, which Delete takes back
    /// and nothing more.
    func testDeleteAfterAHeldKeyThatBecameDeadTakesTheAccentAlone() throws {
        let mac = try XCTUnwrap(MacLayout.installed("com.apple.keylayout.German", keyboardType: 41))
        for repeats in 1...4 {
            let (capture, packets) = rig()
            defer { capture.disableCapture() }
            try use("German", in: capture)
            capture.handleKeyEvent(keyEvent(0x0A, "°", ignoring: "°", NSEvent.ModifierFlags(rawValue: shiftBits)))
            var state: UInt32 = 0, waits = false
            for _ in 0..<repeats {
                let press = mac.press(0x0A, 0, after: state)
                (state, waits) = (press.state, press.accentWaits)
                capture.handleKeyEvent(keyEvent(0x0A, press.types, ignoring: "^", isRepeat: true))
            }
            capture.handleKeyEvent(keyEvent(0x0A, "^", ignoring: "^", [], .keyUp))
            let before = packets().count
            capture.handleKeyEvent(keyEvent(0x33, "\u{7F}", ignoring: "\u{7F}"))
            XCTAssertEqual(typed(Array(packets()[before...])), waits ? "" : "<0E>", "\(repeats) repeats")
        }
    }

    /// ⌥ pressed while a letter is held, which is dead under it: not a tap of
    /// Alt, which goes to the menu bar on the PC, nor the letter again.
    func testOptionPressedWhileALetterIsHeldIsNoTap() throws {
        for (layout, code, letter) in [("US", UInt16(0x0E), "e"), ("German", 0x2D, "n"), ("Spanish-ISO", 0x29, "ñ")] {
            let mac = try XCTUnwrap(MacLayout.installed("com.apple.keylayout." + layout, keyboardType: 41))
            for repeats in 1...3 {
                let (capture, packets) = rig()
                defer { capture.disableCapture() }
                try use(layout, in: capture)
                capture.handleKeyEvent(keyEvent(code, letter, ignoring: letter))
                capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", option, .flagsChanged))
                var state: UInt32 = 0, expected = letter
                for _ in 0..<repeats {
                    let press = mac.press(code, optionKey, after: state)
                    state = press.state
                    expected += press.types
                    capture.handleKeyEvent(keyEvent(code, press.types, ignoring: letter, option, isRepeat: true))
                }
                capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", [], .flagsChanged))
                XCTAssertEqual(typed(packets()), expected, "\(layout), \(repeats) repeats: \(packets())")
                let alt = packets().indices.filter { packets()[$0][0] == SMTInput.Kind.keyScan.rawValue && packets()[$0][3] == 0x38 }
                for (down, up) in zip(alt, alt.dropFirst()) where packets()[down][4] == 1 {
                    XCTAssertGreaterThan(up - down, 1, "\(layout), \(repeats) repeats: \(packets())")
                }
            }
        }
    }

    /// C held under ⌘ while a program types, and let go of before ⌘, which
    /// macOS does not say.
    /// Nor that ⌘ was, when another app has the keyboard by then. The program
    /// types text, a key without ⌘, or both.
    func testAKeyLetGoOfUnderCommandAfterTypedTextIsLetGoOf() {
      for (elsewhere, types, presses) in [(false, true, false), (true, true, false), (false, false, true),
                                          (false, true, true)] {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        let command = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.command.rawValue | 0x8)
        var down: Set<UInt16> = [0x08], flags = command
        capture.isKeyPhysicallyDown = { down.contains($0) }
        capture.modifierFlagsNow = { flags }
        capture.handleKeyEvent(keyEvent(0x37, "", ignoring: "", command, .flagsChanged))
        capture.handleKeyEvent(keyEvent(0x08, "c", ignoring: "c", command))
        if types { capture.sendText("é") }
        if presses {
            capture.handleKeyEvent(keyEvent(0x23, "p", ignoring: "p"))
            capture.handleKeyEvent(keyEvent(0x23, "p", ignoring: "p", [], .keyUp))
        }
        (down, flags) = ([0x07], [])
        capture.handleKeyEvent(elsewhere ? keyEvent(0x07, "x", ignoring: "x")
                                         : keyEvent(0x37, "", ignoring: "", [], .flagsChanged))
        let last = packets().last { $0[0] == SMTInput.Kind.keyScan.rawValue && $0[3] == 0x2E }
        XCTAssertEqual(last?[4], 0, "C stays down, \((elsewhere, types, presses)): \(packets())")
      }
    }

    /// A program types after an ⌥ dead key: that has no accent on it.
    func testTextFromAProgramAfterAnOptionDeadKeyIsWhole() throws {
        for (program, expected) in [("Hi", "Hi"), ("\r", "<1C>"), ("\t", "<0F>"), (" ", " "),
                                    ("é", "é"), ("日", "日"), ("€", "€"), ("A", "A"), ("å", "å")] {
            let (capture, packets) = rig()
            defer { capture.disableCapture() }
            try use("US", in: capture)
            capture.handleKeyEvent(keyEvent(0x0E, "", ignoring: "´", option))
            let before = packets().count
            capture.handleKeyEvent(keyEvent(0x00, program, ignoring: program))
            XCTAssertEqual(typed(Array(packets()[before...])), expected, "\(packets())")
        }
    }

    /// A dead key, another layout, and a dead key of that: only its accent
    /// waits, and typed by the same key again it leaves nothing for Delete.
    func testAnAccentFromAnotherLayoutIsGone() throws {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        try type([(0x21, [])], on: "Belgian", in: capture)
        let shift = NSEvent.ModifierFlags(rawValue: shiftBits)
        try type([(0x16, shift), (0x16, shift), (0x33, [])], on: "Brazilian-ABNT2", in: capture)
        XCTAssertEqual(typed(packets()), "^<0E>")
    }

    /// A Tibetan Mac has a key that looks dead and leaves no accent.
    func testDeleteAfterAKeyThatTypesNothingGoesToThePC() throws {
        let mac = try XCTUnwrap(MacLayout.installed("com.apple.keylayout.Tibetan-Wylie", keyboardType: 41))
        let code = try XCTUnwrap((UInt16(0)...0x32).first {
            mac.press($0, 0).isDead && !mac.press($0, 0, after: 0).accentWaits
        })
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        try type([(code, []), (0x33, [])], on: "Tibetan-Wylie", in: capture)
        XCTAssertTrue(typed(packets()).hasSuffix("<0E>"), "\(code) \(packets())")
    }

    /// Text typed with a key held under ⌥, and that key let go of.
    func testAltPutBackByAReleaseIsNoTap() throws {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        try use("US", in: capture)
        capture.modifierFlagsNow = { [option] in option }
        capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", option, .flagsChanged))
        capture.handleKeyEvent(keyEvent(0x13, "™", ignoring: "2", option))
        capture.sendText("x")
        let before = packets().count
        capture.handleKeyEvent(keyEvent(0x13, "™", ignoring: "2", option, .keyUp))
        capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", [], .flagsChanged))
        XCTAssertTrue(isMasked(Array(packets()[before...])), "\(packets())")
    }

    /// Alt goes down on the PC again after text that was typed without it, and
    /// comes up with nothing pressed.
    func testAltPutBackAfterTextIsNoTap() throws {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        let both = NSEvent.ModifierFlags(rawValue: option.rawValue | shiftBits)
        capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", option, .flagsChanged))
        capture.handleKeyEvent(keyEvent(0x38, "", ignoring: "", both, .flagsChanged))
        capture.modifierFlagsNow = { both }
        capture.sendText("^[")
        let before = packets().count
        capture.handleKeyEvent(keyEvent(0x38, "", ignoring: "", option, .flagsChanged))
        capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", [], .flagsChanged))
        XCTAssertTrue(isMasked(Array(packets()[before...])), "\(packets())")
    }

    /// An event may come without the name of its dead key.
    func testADeadKeyThatNamesNothingIsComposedHere() throws {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        try use("Spanish-ISO", in: capture)
        capture.handleKeyEvent(keyEvent(0x27, "", ignoring: ""))
        capture.handleKeyEvent(keyEvent(0x27, "", ignoring: "", [], .keyUp))
        XCTAssertEqual(packets(), [])
        capture.handleKeyEvent(keyEvent(0x0E, "é", ignoring: "e"))
        XCTAssertEqual(packets(), [press(0x0E, [], "é")])
        // A key that is not dead, and says nothing, is that key.
        capture.handleKeyEvent(keyEvent(0x00, "", ignoring: ""))
        XCTAssertEqual(packets().last, press(0x00))
    }

    /// ⌘A with an accent waiting is ⌘A.
    func testAShortcutAfterADeadKeyKeepsItsLetter() throws {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        try use("French", in: capture)
        capture.charactersUnderCommand = { _ in "a" }
        let command = NSEvent.ModifierFlags(rawValue: commandBits)
        capture.handleKeyEvent(keyEvent(0x21, "", ignoring: "^"))
        capture.handleKeyEvent(keyEvent(0x0C, "â", ignoring: "a", command))
        XCTAssertEqual(packets().last?.last, UInt8(ascii: "a"), "\(packets())")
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

    /// With a key between there is nothing to hide, ⌃⇧ may be meant, and a
    /// game gets no keys of its own accord.
    func testCtrlAndShiftGoUpByThemselvesOtherwise() {
        let both = NSEvent.ModifierFlags(rawValue: shiftBits | commandBits)
        let control = NSEvent.ModifierFlags(rawValue: shiftBits | NSEvent.ModifierFlags.control.rawValue | 0x1)
        for (flags, code, gaming) in [(both, UInt16(0x06), false), (control, nil, false), (both, nil, true)]
            as [(NSEvent.ModifierFlags, UInt16?, Bool)] {
            InputCapture.pointerMode = gaming ? .gaming : .desktop
            defer { InputCapture.pointerMode = .desktop }
            let (capture, packets) = rig()
            capture.handleKeyEvent(key(.flagsChanged, 0x38, "", .init(rawValue: shiftBits)))
            capture.handleKeyEvent(key(.flagsChanged, 0x37, "", flags))
            if let code {
                capture.handleKeyEvent(key(.keyDown, code, "z", flags))
                capture.handleKeyEvent(key(.keyUp, code, "z", flags))
            }
            capture.handleKeyEvent(key(.flagsChanged, 0x37, "", .init(rawValue: shiftBits)))
            capture.handleKeyEvent(key(.flagsChanged, 0x38, "", []))
            XCTAssertFalse(isMasked(packets()), "\(packets())")
            capture.disableCapture()
        }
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

    /// ⌃⇧⌘4 with ⌘ let go of first leaves ⌃⇧ on the PC, its 4 kept here.
    func testAScreenshotToTheClipboardIsNoCtrlShiftTap() {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        let control = NSEvent.ModifierFlags.control.rawValue | 0x1
        for (code, flags) in [(UInt16(0x3B), control), (0x38, control | shiftBits),
                              (0x37, control | shiftBits | commandBits), (0x37, control | shiftBits),
                              (0x38, control), (0x3B, 0)] {
            capture.handleKeyEvent(key(.flagsChanged, code, "", .init(rawValue: flags)))
        }
        XCTAssertTrue(isMasked(packets()), "\(packets())")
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

    /// But not with ⌥, which is Alt there: a Hebrew Mac's ⌥H is Alt+H.
    func testAnOptionKeyOfSeveralCodePointsIsAlt() throws {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        try use("Hebrew", in: capture)
        let typed = try XCTUnwrap(MacLayout.installed("com.apple.keylayout.Hebrew", keyboardType: 41))
            .character(0x04, optionKey)
        XCTAssertGreaterThan(typed.unicodeScalars.count, 1)
        capture.handleKeyEvent(keyEvent(0x3A, "", ignoring: "", option, .flagsChanged))
        capture.handleKeyEvent(keyEvent(0x04, typed, ignoring: "י", option))
        XCTAssertEqual(packets().last, press(0x04, option))
        XCTAssertEqual(text(packets()), "")
    }

    /// ⇧´ is ¨, and Shift is still down for the Delete.
    func testDeleteWithShiftTakesTheAccentBackToo() throws {
        let (capture, packets) = rig()
        defer { capture.disableCapture() }
        try use("US", in: capture)   // the event says it is dead, whatever the layout says
        let shift = NSEvent.ModifierFlags(rawValue: shiftBits)
        capture.handleKeyEvent(keyEvent(0x27, "", ignoring: "¨", shift))
        capture.handleKeyEvent(keyEvent(0x33, "\u{7F}", ignoring: "\u{7F}", shift))
        XCTAssertEqual(packets(), [])
    }

    // Delete takes back the accent, and nothing the PC has.
    func testDeleteAfterADeadKeyDeletesOnlyTheAccent() throws {
        for (typed, layout) in [("´\u{7F}", "US"), ("´\u{8}", "Spanish-ISO"), ("\u{7F}", "US")] {
            let (capture, packets) = rig()
            defer { capture.disableCapture() }
            try use(layout, in: capture)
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

    // An emoji, with a Control let go of in the Character Viewer, and with one
    // held, whatever else is.
    func testTypedTextDoesNotGoUnderAControl() throws {
        let control = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.control.rawValue | 0x1)
        for now in [NSEvent.ModifierFlags(), .init(rawValue: shiftBits), control] {
            let (capture, packets) = rig()
            defer { capture.disableCapture() }
            capture.modifierFlagsNow = { now }
            capture.handleKeyEvent(keyEvent(0x3B, "", ignoring: "", control, .flagsChanged))
            capture.sendText("😀")
            let typed = try XCTUnwrap(packets().firstIndex { $0[0] == SMTInput.Kind.text.rawValue })
            XCTAssertTrue(packets()[..<typed].contains {
                $0[0] == SMTInput.Kind.keyScan.rawValue && $0[3] == 0x1D && $0[4] == 0
            }, "typed with Ctrl down: \(packets())")
        }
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
