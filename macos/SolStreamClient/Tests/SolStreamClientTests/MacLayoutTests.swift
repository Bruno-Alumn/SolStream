import AppKit
import Carbon
import XCTest
import SolStreamLogging
@testable import InputCapture
@testable import MediaSession

/// What ⌥ types on the layouts macOS comes with, asked of the layouts
/// themselves: they are on every Mac, whichever is in use on this one.
final class MacLayoutTests: XCTestCase {
    private func layout(_ name: String, iso: Bool = true) throws -> MacLayout {
        // Apple's own keyboard types: 44 an ANSI one, 45 an ISO one.
        try XCTUnwrap(MacLayout.installed("com.apple.keylayout.\(name)", keyboardType: iso ? 45 : 44),
                      "macOS has no \(name) layout")
    }

    private let nKey: UInt16 = 0x2D

    /// '~' has no key of its own on these: ⌥N, or ⌥ and the accent key.
    func testTheTildeIsAnOptionDeadKeyInMuchOfEurope() throws {
        for name in ["German", "French", "Belgian", "SwissGerman", "SwissFrench", "Austrian"] {
            XCTAssertEqual(try layout(name).symbolOfOptionDeadKey(nKey, shift: false), "~", name)
        }
        for name in ["Swedish-Pro", "Norwegian", "Danish", "Finnish"] {
            XCTAssertEqual(try layout(name).symbolOfOptionDeadKey(0x1E, shift: false), "~", name)
        }
    }

    /// A US Mac's accents stay the PC's Alt and the letter: Alt+N, Alt+E,
    /// Alt+U and Alt+I open menus there, and '`' and '~' have their key.
    func testUSAccentsAreAltAndTheLetter() throws {
        for name in ["US", "ABC", "British"] {
            let layout = try layout(name, iso: name == "British")
            for key in UInt16(0)...0x33 {
                for shift in [false, true] {
                    XCTAssertNil(layout.symbolOfOptionDeadKey(key, shift: shift),
                                 "\(name), key \(key)")
                }
            }
        }
    }

    /// A key that types something, and a dead key pressed without needing ⌥
    /// for its symbol, are neither.
    func testOnlyADeadKeyWithNoOtherWayCounts() throws {
        let german = try layout("German")
        XCTAssertNil(german.symbolOfOptionDeadKey(0x25, shift: false), "⌥L types @ at once")
        XCTAssertTrue(german.typesWithoutOption("^"))
        XCTAssertFalse(german.typesWithoutOption("~"))
    }

    func testPolishLettersAreTheLanguagesOwn() throws {
        let polish = try layout("PolishPro", iso: false)
        for letter in "ąćęłńóśźżĄĆĘŁŃÓŚŹŻ" {
            XCTAssertTrue(polish.isOptionLetter(String(letter)), String(letter))
        }
        // What ⌥ types there that is no Polish letter.
        for other in ["a", "∂", "ß", "~", "\u{A0}", "", "ąć"] {
            XCTAssertFalse(polish.isOptionLetter(other), other)
        }
        XCTAssertTrue(try layout("Latvian").isOptionLetter("ā"))
    }

    /// ⌥O is œ on a French Mac and Alt+O the menu of a French program; a US
    /// or German Mac's ⌥ letters are another language's.
    func testOtherLanguagesKeepTheirAlt() throws {
        XCTAssertFalse(try layout("French").isOptionLetter("œ"))
        XCTAssertFalse(try layout("US", iso: false).isOptionLetter("å"))
        XCTAssertFalse(try layout("German").isOptionLetter("å"))
        // Nor a letter with a key of its own.
        XCTAssertFalse(try layout("Turkish").isOptionLetter("ş"))
    }

    func testWhatAKeyTypes() throws {
        let german = try layout("German")
        XCTAssertTrue(german.characters(0x25).isSuperset(of: ["l", "L", "@"]))
        XCTAssertTrue(german.characters(nKey).isSuperset(of: ["n", "N", "~"]))
    }
}

/// ⌥ through the capture, and what the PC is left thinking of Alt.
final class OptionKeyTests: XCTestCase {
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

    private let option = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x20)
    private let altDown: [UInt8] = [8, 4, 0x00, 0x38, 1, 0x04]
    private let altUp: [UInt8] = [8, 4, 0x00, 0x38, 0, 0x00]
    private let mask: [[UInt8]] = [[6, 4, 0x00, 0xE8, 1, 0x04], [6, 4, 0x00, 0xE8, 0, 0x04]]

    private func makeCapture() -> (InputCapture, () -> [[UInt8]]) {
        let capture = InputCapture()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let view = NSView(frame: window.contentLayoutRect)
        window.contentView = view
        capture.attach(to: view)
        capture.sendsScanCodes = true
        capture.sendsKeyCharacters = true
        capture.keyboardIsISO = { _ in false }
        capture.enableCapture()
        var packets: [[UInt8]] = []
        capture.onInput = { packets.append([UInt8]($0)) }
        return (capture, { packets })
    }

    private func key(_ type: NSEvent.EventType, _ code: UInt16, _ characters: String,
                     ignoring: String? = nil, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: 0, context: nil, characters: characters,
                         charactersIgnoringModifiers: ignoring ?? characters,
                         isARepeat: false, keyCode: code)!
    }

    /// ⌥Space, for a launcher on this Mac: the window loses the keyboard with
    /// ⌥ down, and Alt must not come up alone on the PC.
    func testLosingTheKeyboardUnderOptionIsNoTapOfAlt() {
        let (capture, packets) = makeCapture()
        capture.handleKeyEvent(key(.flagsChanged, 0x3A, "", flags: option))
        XCTAssertEqual(packets(), [altDown])
        capture.disableCapture()
        XCTAssertEqual(packets(), [altDown] + mask + [altUp])
    }

    /// Without ⌥ there is nothing to mask.
    func testLosingTheKeyboardUnderShiftSendsItsReleaseAlone() {
        let (capture, packets) = makeCapture()
        let shift = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.shift.rawValue | 0x2)
        capture.handleKeyEvent(key(.flagsChanged, 0x38, "", flags: shift))
        capture.disableCapture()
        XCTAssertEqual(packets().map { $0[0] }, [8, 8])
    }

    /// A German Mac's ⌥N and a space: '~', and no Alt+N on the way.
    func testAGermanTildeIsTyped() {
        let (capture, packets) = makeCapture()
        defer { capture.disableCapture() }
        capture.isOptionSymbolKey = { $0.keyCode == 0x2D }
        capture.handleKeyEvent(key(.flagsChanged, 0x3A, "", flags: option))
        capture.handleKeyEvent(key(.keyDown, 0x2D, "", ignoring: "~", flags: option))
        capture.handleKeyEvent(key(.keyUp, 0x2D, "~", flags: option))
        capture.handleKeyEvent(key(.flagsChanged, 0x3A, ""))
        capture.handleKeyEvent(key(.keyDown, 0x31, "~", ignoring: " "))
        XCTAssertEqual(packets(), [altDown] + mask + [altUp]
                       + [[8, 6, 0x00, 0x39, 1, 0, 0x00, 0x7E]])
    }

    /// Typed fast, with ⌥ still down for the space: the layout types the
    /// accent and ⌥Space's no-break space, and the PC wants the accent.
    func testATildeTypedWithOptionStillDown() {
        let (capture, packets) = makeCapture()
        defer { capture.disableCapture() }
        capture.isOptionSymbolKey = { $0.keyCode == 0x2D }
        capture.handleKeyEvent(key(.flagsChanged, 0x3A, "", flags: option))
        capture.handleKeyEvent(key(.keyDown, 0x2D, "", ignoring: "~", flags: option))
        capture.handleKeyEvent(key(.keyDown, 0x31, "~\u{A0}", ignoring: "\u{A0}", flags: option))
        XCTAssertEqual(packets(), [altDown] + mask + [[8, 6, 0x00, 0x39, 1, 0x04, 0x00, 0x7E]])
    }

    /// The same with an accent no ASCII has, from a dead key of its own: the
    /// accent, and not Alt+Space, which opens the window's menu.
    func testAnAccentTypedWithOptionDownForTheSpace() {
        let (capture, packets) = makeCapture()
        defer { capture.disableCapture() }
        capture.handleKeyEvent(key(.keyDown, 0x18, "", ignoring: "´"))
        capture.handleKeyEvent(key(.flagsChanged, 0x3A, "", flags: option))
        capture.handleKeyEvent(key(.keyDown, 0x31, "´\u{A0}", ignoring: "\u{A0}", flags: option))
        XCTAssertEqual(packets(), [altDown, [8, 6, 0x00, 0x39, 1, 0x04, 0x00, 0xB4]])
    }

    /// ⌘ pressed before the dead key came up, and its release never seen: the
    /// next N is an N.
    func testAKeyIsNotSwallowedAfterItsReleaseWasLost() {
        let (capture, packets) = makeCapture()
        defer { capture.disableCapture() }
        capture.isOptionSymbolKey = { $0.keyCode == 0x2D }
        capture.handleKeyEvent(key(.keyDown, 0x2D, "", ignoring: "~", flags: option))
        capture.handleKeyEvent(key(.flagsChanged, 0x3A, ""))
        let before = packets().count
        capture.handleKeyEvent(key(.keyDown, 0x2D, "n"))
        XCTAssertEqual(Array(packets()[before...]), [[8, 6, 0x00, 0x31, 1, 0, 0x00, 0x6E]])
    }

    /// ⌥ let go of in a launcher that never took the window's keyboard: the
    /// next key says so, and Alt does not come up alone. Its own release,
    /// with nothing else pressed, is a tap of Alt as on a PC.
    func testOptionLetGoElsewhereIsNoTapOfAlt() {
        let (capture, packets) = makeCapture()
        defer { capture.disableCapture() }
        capture.handleKeyEvent(key(.flagsChanged, 0x3A, "", flags: option))
        capture.handleKeyEvent(key(.keyDown, 0x00, "a"))
        XCTAssertEqual(Array(packets().prefix(4)), [altDown] + mask + [altUp])

        let (tapped, taps) = makeCapture()
        defer { tapped.disableCapture() }
        tapped.handleKeyEvent(key(.flagsChanged, 0x3A, "", flags: option))
        tapped.handleKeyEvent(key(.flagsChanged, 0x3A, ""))
        XCTAssertEqual(taps(), [altDown, altUp])
    }

    /// A Polish Mac's ⌥A goes with its letter; a US Mac's as Alt+A.
    func testAPolishLetterIsTyped() {
        for (polish, wanted) in [(true, [8, 6, 0x00, 0x1E, 1, 0x04, 0x01, 0x05]),
                                 (false, [8, 4, 0x00, 0x1E, 1, 0x04])] as [(Bool, [UInt8])] {
            let (capture, packets) = makeCapture()
            defer { capture.disableCapture() }
            capture.isOptionLetter = { letter, _ in polish && letter == "ą" }
            capture.keyTypes = { _, _ in ["a", "A", "ą", "Ą"] }
            capture.handleKeyEvent(key(.flagsChanged, 0x3A, "", flags: option))
            capture.handleKeyEvent(key(.keyDown, 0x00, "ą", flags: option))
            XCTAssertEqual(packets(), [altDown, wanted])
        }
    }
}
