import Carbon
import Foundation

/// A keyboard layout of this Mac, asked what its keys type.
///
/// Main thread only, as the input source calls it is made with are.
struct MacLayout {
    private let table: Data
    private let keyboardType: UInt32
    /// The first of the languages the layout says it is for: its own. The
    /// rest are whatever else can be written with it, dozens for some.
    let language: String?

    /// The layout in use, or nil when it has no table to ask.
    static func current(keyboardType: UInt32) -> MacLayout? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
            return nil
        }
        return MacLayout(source: source, keyboardType: keyboardType)
    }

    /// Any layout macOS comes with, switched on or not, by its identifier.
    static func installed(_ identifier: String, keyboardType: UInt32) -> MacLayout? {
        let wanted = [kTISPropertyInputSourceID: identifier] as CFDictionary
        guard let found = TISCreateInputSourceList(wanted, true)?.takeRetainedValue(),
              let source = (found as? [TISInputSource])?.first else { return nil }
        return MacLayout(source: source, keyboardType: keyboardType)
    }

    private init?(source: TISInputSource, keyboardType: UInt32) {
        func property(_ key: CFString) -> AnyObject? {
            TISGetInputSourceProperty(source, key).map {
                Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue()
            }
        }
        guard let table = property(kTISPropertyUnicodeKeyLayoutData) as? Data, !table.isEmpty else {
            return nil
        }
        self.table = table
        self.keyboardType = keyboardType
        language = (property(kTISPropertyInputSourceLanguages) as? [String])?.first
    }

    /// What a key types with `modifiers`, Carbon's `shiftKey`, `optionKey` and
    /// `alphaLock`. A dead key types nothing and leaves its accent in `accent`
    /// for the next key; with `accent` nil it types the accent itself.
    private func typed(_ keyCode: UInt16, _ modifiers: Int, accent: inout UInt32?) -> String {
        var state = accent ?? 0
        var length = 0
        var units = [UniChar](repeating: 0, count: 8)
        let status = table.withUnsafeBytes { bytes -> OSStatus in
            guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else {
                return OSStatus(paramErr)
            }
            return UCKeyTranslate(layout, keyCode, UInt16(kUCKeyActionDown),
                                  UInt32((modifiers >> 8) & 0xFF), keyboardType,
                                  accent == nil ? OptionBits(kUCKeyTranslateNoDeadKeysMask) : 0,
                                  &state, units.count, &length, &units)
        }
        if accent != nil { accent = state }
        guard status == noErr, length > 0 else { return "" }
        return String(utf16CodeUnits: units, count: length)
    }

    /// What a key types with `modifiers`, a dead key its own accent.
    func character(_ keyCode: UInt16, _ modifiers: Int) -> String {
        var none: UInt32?
        return typed(keyCode, modifiers, accent: &none)
    }

    /// What a press of a key does with `modifiers` when no accent waits for it:
    /// the text it types, or nothing, the key being dead.
    func press(_ keyCode: UInt16, _ modifiers: Int) -> (types: String, isDead: Bool) {
        var accent: UInt32? = 0
        let types = typed(keyCode, modifiers, accent: &accent)
        return (types, types.isEmpty && accent != 0)
    }

    /// What a press types and leaves for the next key when `state` is what the
    /// ones before it left, and whether there is an accent in it: a second dead key
    /// types the first one's, and leaves its own on some layouts only.
    func press(_ keyCode: UInt16, _ modifiers: Int, after state: UInt32)
        -> (types: String, state: UInt32, accentWaits: Bool) {
        var left: UInt32? = state
        let types = typed(keyCode, modifiers, accent: &left)
        // Not by whether it is 0: it can have flags alone in it.
        var probe = left
        return (types, left ?? 0, typed(UInt16(kVK_Delete), 0, accent: &probe) != "\u{8}")
    }

    /// Everything a key types, with each state of Shift, Caps Lock and Option.
    func characters(_ keyCode: UInt16) -> Set<String> {
        var all: Set<String> = []
        for shift in [0, shiftKey] {
            for caps in [0, alphaLock] {
                for option in [0, optionKey] {
                    all.insert(character(keyCode, shift | caps | option))
                }
            }
        }
        all.remove("")
        return all
    }

    /// Whether a key of the layout types `character` without Option, an
    /// accent on a dead key included. The keys of the main block only, 0x33
    /// and below: the keypad and what is past it have no layout.
    func typesWithoutOption(_ character: String) -> Bool {
        (0...0x33).contains { key in
            self.character(key, 0) == character || self.character(key, shiftKey) == character
        }
    }

    /// The symbol a dead key pressed with Option stands for, if Option is the
    /// only way to it: '~' on ⌥N of a German, French or Belgian Mac, ⌥¨ of a
    /// Swedish one, which no key of theirs types alone.
    ///
    /// ASCII only, being what the accent makes with a space after it. A US
    /// Mac's ⌥N makes '˜' and ⌥E '´', accents no PC program asks for, and its
    /// '`' has a key: all of those stay the PC's Alt and the letter.
    func symbolOfOptionDeadKey(_ keyCode: UInt16, shift: Bool) -> String? {
        var accent: UInt32? = 0
        guard typed(keyCode, optionKey | (shift ? shiftKey : 0), accent: &accent).isEmpty,
              accent != 0 else { return nil }
        let symbol = typed(UInt16(kVK_Space), 0, accent: &accent)
        guard symbol.utf8.count == 1, symbol != " ", !typesWithoutOption(symbol) else { return nil }
        return symbol
    }

    /// The languages whose Mac layouts put letters of the language itself
    /// under Option, with no other way to type them -- ą, ę and ł of Polish.
    ///
    /// Named, not worked out from which letters a language uses: French uses
    /// œ and has it at ⌥O, but is written without it all day, while Alt+O is
    /// a menu of every French program.
    private static let languagesWithOptionLetters: Set<String> =
        ["pl", "lv", "tr", "ga", "cy", "mi", "haw", "sm", "to", "ha", "ig", "yo"]

    /// Whether `character`, typed with Option, is a letter of the layout's own
    /// language that only Option types.
    func isOptionLetter(_ character: String) -> Bool {
        guard let language, Self.languagesWithOptionLetters.contains(language),
              character.unicodeScalars.count == 1,
              let scalar = character.unicodeScalars.first, !scalar.isASCII,
              let small = character.lowercased().unicodeScalars.first,
              let letters = Locale(identifier: language).exemplarCharacterSet,
              letters.contains(small) else { return false }
        return !typesWithoutOption(character)
    }
}
