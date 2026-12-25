// SMTInput.swift — input events, and why they carry a sequence number.
//
// UDP loses packets and input is not idempotent. A lost key-up leaves a key held
// down; a lost button-up leaves a drag running. So every event carries a
// sequence number, this side repeats recent events on later datagrams, and the
// host deduplicates on the sequence rather than trusting arrival. Repetition is
// then free, which is what makes it safe to be generous with it.
//
// A builder returns one event as `[kind, bodyLength] + body`. The sequence
// number, the redundancy and the framing are added by MediaClient, which is the
// only thing that knows what has been acknowledged.

import Foundation

public enum SMTInput {

    public enum Kind: UInt8 {
        case mouseAbs = 1
        case mouseRel = 2
        case button = 3
        case scrollV = 4
        case scrollH = 5
        case key = 6
        case text = 7
        /// A key by position: a set-1 scan code. Only for a host whose
        /// `media open` reply said "scancodes"; see `scanKey`.
        case keyScan = 8
    }

    /// Mouse buttons, numbered the way the host's SendInput switch expects.
    public enum MouseButton: UInt8 {
        case left = 1
        case middle = 2
        case right = 3
        case extra1 = 4
        case extra2 = 5
    }

    /// Sent alongside a key event. The modifier keys arrive as their own key
    /// events, so the host does not act on those bits -- but a host that wants
    /// to resynchronise a stuck modifier needs to be told what this side
    /// believes.
    public struct Modifiers: OptionSet, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }

        public static let shift = Modifiers(rawValue: 0x01)
        public static let control = Modifiers(rawValue: 0x02)
        public static let alt = Modifiers(rawValue: 0x04)
        public static let meta = Modifiers(rawValue: 0x08)
        /// The Mac's Caps Lock is on. A host that takes `scanKey` acts on this
        /// one: before a key goes down it presses its own Caps Lock if it is
        /// not the same, so the two cannot drift apart. A host that predates
        /// it ignores the whole byte.
        public static let capsLock = Modifiers(rawValue: 0x10)
        /// What follows the key names the key to press rather than a
        /// character to type; see `shortcutKey`, the only thing that sets it.
        static let namesKey = Modifiers(rawValue: 0x20)
    }

    /// One event, as `[kind, bodyLength] + body`.
    ///
    /// THE DECLARED LENGTH AND THE APPENDED LENGTH MUST BE THE SAME NUMBER.
    /// This used to write `min(body.count, 255)` and then append the whole
    /// body, and a body over 255 bytes was not a truncated event, it was the
    /// end of input for the session: the host advances its parser by exactly
    /// the declared length, so it lands inside the body, reads four of those
    /// bytes as the next event's sequence number, and that garbage number
    /// becomes `highest_`. Every real event after it is then more than 1024
    /// behind the dedupe window and discarded as a duplicate, silently, for as
    /// long as the session lasts.
    ///
    /// Refusing is the only answer that keeps the invariant true without
    /// inventing bytes or dropping some of them unannounced. Nothing below can
    /// reach it -- the fixed-shape builders are four bytes at most and `text`
    /// splits before it gets here -- so this is here to stop a future builder
    /// reintroducing the fault, not to handle a case that occurs.
    static func event(_ kind: Kind, _ body: Data) -> Data {
        guard body.count <= 255 else { return Data() }
        var out = Data(capacity: body.count + 2)
        out.append(kind.rawValue)
        out.append(UInt8(body.count))
        out.append(body)
        return out
    }

    static func be16(_ value: UInt16) -> Data {
        Data([UInt8(value >> 8), UInt8(value & 0xFF)])
    }

    /// Absolute pointer position, as a fraction of the streamed picture.
    ///
    /// Normalised here rather than sent in pixels, so the host maps it onto
    /// whatever the captured window's rectangle currently is. A window that is
    /// resized on the host therefore needs no renegotiation for the pointer to
    /// keep landing in the right place.
    public static func mouseMoveAbsolute(x: Int, y: Int,
                                         referenceWidth: Int,
                                         referenceHeight: Int) -> Data {
        let width = max(1, referenceWidth)
        let height = max(1, referenceHeight)
        let nx = UInt16(clamping: max(0, min(width, x)) * 65535 / width)
        let ny = UInt16(clamping: max(0, min(height, y)) * 65535 / height)
        return event(.mouseAbs, be16(nx) + be16(ny))
    }

    public static func mouseMoveRelative(deltaX: Int, deltaY: Int) -> Data {
        let dx = UInt16(bitPattern: Int16(clamping: deltaX))
        let dy = UInt16(bitPattern: Int16(clamping: deltaY))
        return event(.mouseRel, be16(dx) + be16(dy))
    }

    public static func mouseButton(_ button: MouseButton, pressed: Bool) -> Data {
        event(.button, Data([button.rawValue, pressed ? 1 : 0]))
    }

    /// Vertical scroll, in Windows wheel units: 120 to a click.
    public static func scroll(amount: Int) -> Data {
        event(.scrollV, be16(UInt16(bitPattern: Int16(clamping: amount))))
    }

    public static func horizontalScroll(amount: Int) -> Data {
        event(.scrollH, be16(UInt16(bitPattern: Int16(clamping: amount))))
    }

    /// A key event carrying a Windows virtual key code.
    public static func key(code: UInt16, pressed: Bool, modifiers: Modifiers) -> Data {
        event(.key, be16(code) + Data([pressed ? 1 : 0, modifiers.rawValue]))
    }

    /// A key event carrying the key's position: a set-1 scan code, with 0xE0 in
    /// the high byte for an extended key.
    ///
    /// The same shape as `key`, under a kind of its own, so that a host which
    /// predates it counts it as one it does not know rather than pressing the
    /// wrong key -- although it is only ever sent to a host that said it takes
    /// it, and every host still takes `key`.
    ///
    /// `character`, for a host that said "scancodes" 2, is what this Mac's
    /// keyboard layout typed with the key, which the host then types instead
    /// of what its own layout makes of the position: UTF-16 big-endian after
    /// the four bytes, which an older host never reads.
    public static func scanKey(code: UInt16, pressed: Bool, modifiers: Modifiers,
                               character: String? = nil) -> Data {
        var body = be16(code) + Data([pressed ? 1 : 0, modifiers.rawValue])
        for unit in (character ?? "").utf16 { body += be16(unit) }
        return event(.keyScan, body)
    }

    /// The press of a letter in a shortcut, for a host that said "scancodes"
    /// 3: the key by position as in `scanKey`, then the letter it is on this
    /// Mac, `a` to `z` in ASCII, as one UTF-16 unit where a character goes.
    /// `namesKey` tells the two apart. The host presses the key that is that
    /// letter on its own layout, or this position when it has none, and
    /// touches no modifier. Its release is `scanKey`'s, which lets go of
    /// whichever key went down.
    public static func shortcutKey(code: UInt16, letter: UInt8, modifiers: Modifiers) -> Data {
        event(.keyScan, be16(code) + Data([1, modifiers.union(.namesKey).rawValue])
                        + be16(UInt16(letter)))
    }

    /// The key or button an event presses or lets go of, and whether it lets
    /// go; nil for an event that holds nothing down -- a move, a scroll, text.
    ///
    /// A key by virtual key and the same key by scan code are different
    /// targets, which costs nothing: a session sends one kind or the other.
    static func holdTarget(of event: Data) -> (target: UInt32, releases: Bool)? {
        let start = event.startIndex
        guard event.count >= 2, let kind = Kind(rawValue: event[start]) else { return nil }
        let bodyCount = event.count - 2
        guard bodyCount == Int(event[start + 1]) else { return nil }
        let body = start + 2
        let kindBits = UInt32(kind.rawValue) << 16
        switch kind {
        case .button where bodyCount >= 2:
            return (kindBits | UInt32(event[body]), event[body + 1] == 0)
        case .key, .keyScan:
            guard bodyCount >= 3 else { return nil }
            let code = UInt32(event[body]) << 8 | UInt32(event[body + 1])
            return (kindBits | code, event[body + 2] == 0)
        default:
            return nil
        }
    }

    /// The events that say how things now stand, as indices: the last one for
    /// each key and button, a press the hand is still holding as much as a
    /// release, and where the pointer was last put.
    ///
    /// What must outlive the moment MediaClient stops repeating a host that
    /// is not acknowledging. Everything else can go: a step of the mouse or a
    /// scroll is stale by then. But a release dropped there was a key or
    /// button held on the PC with nothing left anywhere to let it go -- let go
    /// of W during a Wi-Fi roam and the character walked on until W was
    /// pressed again. And a press dropped was a drag that never started. Only
    /// the last event for each, so an old release can never arrive after a
    /// newer press of the same key and let go of a key the hand is holding.
    /// `events` must be in sequence order.
    static func stillOwed(_ events: [(seq: UInt32, blob: Data)]) -> Set<Int> {
        var last: [UInt32: Int] = [:]
        var place: Int?
        for (index, event) in events.enumerated() {
            if let hold = holdTarget(of: event.blob) { last[hold.target] = index }
            place = placeAfter(event.blob, at: index, was: place)
        }
        return Set(last.values).union([place].compactMap { $0 })
    }

    /// Whether an event says something of its own: a key, a button, typed
    /// text. Not a move or a scroll, of which a later one makes up for one
    /// lost.
    static func isSaidOnce(_ event: Data) -> Bool {
        holdTarget(of: event) != nil || event.first == Kind.text.rawValue
    }

    /// `chosen`, and what each of them needs before it to mean what it did.
    ///
    /// A key, a scroll, a button or text needs every other key and button to
    /// stand as it did when it was sent, so the last event of each before it.
    /// A press: C without the Control before it types a letter over what was
    /// selected, and a Shift-click is a click. And a release just as much: the
    /// PC may hold that Control still, or be sent its press for another key's
    /// sake, and W pressed after it was let go of closed a tab. A button needs
    /// the pointer's place too. It acts where the PC's pointer is, and when
    /// what was lost took the moves with it, that is where the pointer was
    /// before the loss: the click would land on something else.
    static func withNeeds(_ chosen: Set<Int>,
                          in events: [(seq: UInt32, blob: Data)]) -> Set<Int> {
        var last: [UInt32: Int] = [:]
        var place: Int?
        var needs = [[Int]](repeating: [], count: events.count)
        for (index, event) in events.enumerated() {
            let hold = holdTarget(of: event.blob)
            let kind = event.blob.first.flatMap(Kind.init(rawValue:))
            if let hold { last[hold.target] = nil }
            // A key let go of needs nothing: it is up whatever else is down.
            // A button let go of drops what it was dragging, which Control
            // held makes a copy.
            if kind == .button || kind == .text || kind == .scrollV || kind == .scrollH
                || hold?.releases == false {
                needs[index] = Array(last.values)
            }
            if kind == .button, let place { needs[index].append(place) }
            if let hold { last[hold.target] = index }
            place = placeAfter(event.blob, at: index, was: place)
        }
        // From the last: what one needs comes before it, and has needs too.
        var all = chosen
        for index in events.indices.reversed() where all.contains(index) {
            all.formUnion(needs[index])
        }
        return all
    }

    /// Which event put the pointer where it is, after `event`. None once it
    /// has moved by steps: no event says where it is then.
    private static func placeAfter(_ event: Data, at index: Int, was place: Int?) -> Int? {
        switch event.first.flatMap(Kind.init(rawValue:)) {
        case .mouseAbs: return index
        case .mouseRel: return nil
        default: return place
        }
    }

    /// Characters no keycode can express, as UTF-16 code units.
    ///
    /// Several events rather than one, because the length byte above stops at
    /// 255 and a paste of any length would otherwise walk straight past it.
    /// Each element is one event for `MediaClient.sendInput`, so each gets its
    /// own sequence number and its own acknowledgement; the host injects code
    /// units in the order the events arrive and is indifferent to where a run
    /// of text was divided.
    ///
    /// The split is by SCALAR, not by byte. A cut on an odd byte would hand the
    /// host half a code unit, and a cut between the two halves of a surrogate
    /// pair would turn one emoji into two lone surrogates -- both of which the
    /// host would inject as garbage rather than reject. 254 bytes, which is 127
    /// code units, is the most the length byte can describe without the last
    /// one being cut in half.
    public static func text(_ string: String) -> [Data] {
        var events: [Data] = []
        var body = Data()
        for scalar in string.unicodeScalars {
            let units = Array(String(scalar).utf16)
            if !body.isEmpty && body.count + units.count * 2 > 254 {
                events.append(event(.text, body))
                body = Data()
            }
            for unit in units { body.append(be16(unit)) }
        }
        if !body.isEmpty { events.append(event(.text, body)) }
        return events
    }
}
