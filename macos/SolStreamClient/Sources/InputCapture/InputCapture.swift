import AppKit
import Carbon
import MediaSession
import SolStreamLogging

/// Turns local macOS keyboard and mouse events into SMT/1 input events.
///
/// Uses ONLY local NSView monitoring (`addLocalMonitorForEvents`), never a
/// CGEventTap, which means no Accessibility permission is required and events
/// are captured only while our window is key — local interaction can never leak
/// to the remote host while you are using another app. The one exception is a
/// scroll made over the picture itself, which macOS gives to the window under
/// the pointer whichever has the keyboard: see `handleViewScroll`.
public final class InputCapture {
    /// Receives ready-to-send packets built by `InputProtocol`.
    public var onInput: ((Data) -> Void)?

    /// The region of the streamed canvas this view displays, in canvas pixels,
    /// and the canvas's full size. Pointer positions must be sent in canvas
    /// coordinates.
    ///
    /// The contract changed with the transport and this comment did not, which
    /// for a coordinate contract is the worst kind of stale: it said the host
    /// rescales from a reference rectangle the packet declares. SMT/1 carries no
    /// reference rectangle. `kInputMouseAbs` is two 16-bit values normalised
    /// 0..65535 across the host's TARGET — the streamed window's DWM frame bounds
    /// for a window capture, the monitor rectangle for a display capture — and
    /// `InputInjector::ScreenPoint` is the only thing that turns those into
    /// pixels. So this side owes it a fraction of the canvas, and the crop is
    /// this side's business alone.
    public var sourceRect: CGRect?
    public var canvasSize: CGSize?
    /// Display pixels to a canvas pixel: 1 unless the display is bigger than
    /// the encoder takes and was scaled into the canvas. Relative motion is
    /// in display pixels -- Windows moves its pointer by those -- while the
    /// crop it is measured against is in the canvas's.
    public var displayPixelsPerCanvasPixel: CGFloat = 1

    /// How far inside the crop to keep the host pointer, in canvas pixels.
    ///
    /// The outer band of a window is its resize grab area, and a drag starting
    /// there begins a resize on the host — which is not something the user
    /// should be able to do from inside the picture, since the macOS window
    /// frame is what owns the size. Positions are pinned to the inside of this
    /// band rather than dropped, so the pointer still tracks right up to the
    /// edge of the usable area; it simply never lands on the border itself, and
    /// so never turns into a resize arrow or starts a drag there.
    public var edgeGuard: CGFloat = 0
    /// Whether the crop's top is the host window's own top edge. With the
    /// application's title bar left out of the picture it is not -- it is
    /// inside the window, below the strip -- and has no resize border to keep
    /// off: guarded, clicks on a tab strip there landed the guard's width lower
    /// than aimed.
    public var guardsTopEdge = true

    private weak var targetView: NSView?
    private var keyboardMonitor: Any?
    private var mouseMonitor: Any?
    private var isCapturing = false

    // MARK: Pointer mode

    /// How the mouse reaches the host.
    ///
    /// Desktop sends where the pointer IS: an absolute position inside the
    /// picture, so the host cursor lands exactly under the Mac's -- right for
    /// every ordinary application. Games want the opposite. A first-person game
    /// reads raw motion and recentres its own cursor, so absolute positions
    /// either do nothing or snap the view about, and the Mac's cursor leaving
    /// the window stops the turn dead. Gaming captures the mouse on a click
    /// inside the picture -- hidden, held still, only movement sent -- until
    /// ⌃⌥ releases it, or the window stops being the key one. With
    /// `followsHostCursor` it also follows the game: see `CapturePolicy`.
    public enum PointerMode: String, CaseIterable {
        case desktop, gaming
    }

    public static let pointerModeChanged = Notification.Name("SolStream.pointerModeChanged")
    private static let pointerModeKey = "SolStream.pointerMode"

    /// One mode for every streamed window, remembered across launches.
    public static var pointerMode: PointerMode {
        get {
            UserDefaults.solStream.string(forKey: pointerModeKey)
                .flatMap(PointerMode.init(rawValue:)) ?? .desktop
        }
        set {
            guard newValue != pointerMode else { return }
            UserDefaults.solStream.set(newValue.rawValue, forKey: pointerModeKey)
            Log.info("[input] pointer mode: \(newValue.rawValue)")
            NotificationCenter.default.post(name: pointerModeChanged, object: nil)
        }
    }

    private static let sensitivityKey = "SolStream.gamingSensitivity"
    private static let followsCursorKey = "SolStream.followsHostCursor"

    /// Multiplier on relative motion while the mouse is captured for a game,
    /// remembered across launches. 1 is the Mac's own feel.
    public static var gamingSensitivity: Double {
        get {
            let stored = (UserDefaults.solStream.object(forKey: sensitivityKey) as? NSNumber)?
                .doubleValue ?? 1
            // NaN passes the clamps, and reached the motion's integer conversion.
            return stored.isFinite ? min(max(stored, 0.25), 4) : 1
        }
        set {
            UserDefaults.solStream.set(min(max(newValue, 0.25), 4), forKey: sensitivityKey)
            NotificationCenter.default.post(name: pointerModeChanged, object: nil)
        }
    }

    /// In gaming mode, capture the mouse while the PC hides its cursor and give
    /// it back the moment the PC shows one -- a game's pause menu -- rather than
    /// only on a click and on ⌃⌥. On by default; a host too old to report its
    /// cursor's visibility simply never triggers it.
    public static var followsHostCursor: Bool {
        get { UserDefaults.solStream.object(forKey: followsCursorKey) as? Bool ?? true }
        set {
            UserDefaults.solStream.set(newValue, forKey: followsCursorKey)
            NotificationCenter.default.post(name: pointerModeChanged, object: nil)
        }
    }

    /// The mouse is captured for a game: cursor hidden and decoupled.
    public private(set) var isPointerCaptured = false
    /// Sub-pixel motion carried between events, so slow movement is not lost
    /// to rounding.
    private var relativeResidual = CGPoint.zero
    /// `gamingSensitivity`, read when the mouse is taken and when it changes
    /// rather than from the defaults on every move of a 1000 Hz mouse.
    private var sensitivity = CGFloat(InputCapture.gamingSensitivity)
    /// `pointerMode` and `followsHostCursor`, read when capture starts and
    /// when they change, for the same reason.
    private var mode = InputCapture.pointerMode
    private var followsCursor = InputCapture.followsHostCursor
    /// Runs on the main thread, and so before the post that changed a
    /// setting returns: nothing reads the copies above stale.
    private var modeObserver: NSObjectProtocol?
    /// The screen locking, the session switching away, the displays sleeping;
    /// see `enableCapture`. The first is the distributed center's, the rest
    /// the workspace's.
    private var lockObservers: [NSObjectProtocol] = []
    private var policy = CapturePolicy()

    /// Whether the host reports its cursor going away and coming back, so
    /// gaming mode can follow it. Set by the owner when the host says so on a
    /// push of its own; otherwise learned from watching it do both.
    public var hostReportsCursorVisibility: Bool {
        get { policy.hostReportsVisibility }
        set { policy.hostReportsVisibility = newValue }
    }

    /// Whether gaming mode may take the mouse in this window at all. False
    /// for the mirror of a dialog, whose pointer is always the Mac's: it is
    /// never told whether the PC's cursor is hidden, so in gaming mode it
    /// behaved as with a PC too old to say, and every click in a Save As
    /// took the mouse and hid the pointer over it. Set before capture starts.
    public var allowsPointerCapture = true

    /// Told when the mouse is taken (true) and given back (false), so the
    /// window can say how to get it back.
    public var onPointerCaptureChanged: ((Bool) -> Void)?

    /// What capturing does to the real cursor: decouples it from the mouse,
    /// so it stays put while the mouse still reports motion, and hides it, so
    /// it is not a stray arrow over the game -- or undoes both. Replaceable so
    /// the tests can take the mouse without taking it from whoever runs them.
    var lockSystemPointer: (Bool) -> Void = { locked in
        CGAssociateMouseAndMouseCursorPosition(locked ? 0 : 1)
        if locked { NSCursor.hide() } else { NSCursor.unhide() }
    }

    /// Where a test says the pointer is, as a unit point in the picture, or
    /// nil for not over it. Unset, the window server is asked.
    var pointerStandIn: (() -> CGPoint?)?

    /// The modifier keys the host was last brought to, as device bits, so
    /// transitions can be turned into individual key down/up events; see
    /// `heldModifierBits`.
    private var lastDeviceFlags: UInt = 0

    /// The host takes keys by position, as scan codes, and so is sent them
    /// that way: the PC's own layout then decides what a key types. Set by the
    /// owner from the session's answer. A host that predates it is sent the
    /// Windows virtual key at the key's place on a US keyboard, which is all it
    /// takes. See `KeyboardMap`.
    public var sendsScanCodes = false

    /// The host types, for a key sent by position, the character this Mac's
    /// layout made, sent along with it: a Spanish Mac's Ñ is Ñ on a US PC, not
    /// the ';' at that place there. Set by the owner from the session's answer
    /// ("scancodes" 2); see `characterToSend`.
    public var sendsKeyCharacters = false

    /// Keys down on the host with the character they type, so a repeat types
    /// that character again rather than the key's position.
    private var keyCharacters: [UInt16: String] = [:]

    /// The host presses a shortcut's key by the letter it is on this Mac,
    /// sent along with it: a French Mac's ⌘A is Ctrl+A on a US PC, not the
    /// Ctrl+Q of that place there. Set by the owner from the session's answer
    /// ("scancodes" 3); see `shortcutLetter`.
    public var sendsShortcutLetters = false

    /// Keys down on the host that were pressed for their letter, so a repeat
    /// is of that letter again.
    private var keyLetters: [UInt16: UInt8] = [:]

    /// What a key types with ⌘ alone held, whatever else is. Replaceable so
    /// the tests do not depend on the layout of the Mac that runs them.
    var charactersUnderCommand: (NSEvent) -> String? = {
        $0.characters(byApplyingModifiers: .command)
    }

    /// What an event's key does on the layout with the modifiers held, when no
    /// accent waits for it; nil when the layout cannot be asked. Replaceable
    /// for the tests, as `keyTypes` is.
    var pressAlone: (NSEvent) -> (types: String, isDead: Bool)? = { event in
        InputCapture.layout(for: event)?.press(event.keyCode,
                                               InputCapture.layoutModifiers(event.modifierFlags))
    }

    /// `MacLayout.press(_:_:after:)` for an event's key.
    var pressAfter: (NSEvent, UInt32) -> (types: String, state: UInt32, accentWaits: Bool)? = { event, state in
        InputCapture.layout(for: event)?.press(event.keyCode, InputCapture.layoutModifiers(event.modifierFlags),
                                               after: state)
    }

    /// The modifiers a layout types by, as `MacLayout` takes them.
    static func layoutModifiers(_ flags: NSEvent.ModifierFlags) -> Int {
        (flags.contains(.shift) ? shiftKey : 0) | (flags.contains(.option) ? optionKey : 0)
            | (flags.contains(.capsLock) ? alphaLock : 0)
    }

    /// Dead keys pressed while characters go with keys: this Mac composes the
    /// accent with the next key itself, so neither half of one goes to the
    /// host.
    private var swallowedDeadKeys: Set<UInt16> = []
    /// The last key pressed was one of them: its accent waits, on this Mac
    /// alone.
    private var accentWaits = false
    /// That accent, as the layout has it.
    private var accentState: UInt32 = 0
    /// Keys whose press went as text, to swallow the release of.
    private var keysSentAsText: Set<UInt16> = []

    /// Whether a key event came from an ISO keyboard, which decides two keys'
    /// places. Replaceable so the tests do not depend on the keyboard of the
    /// Mac that runs them.
    var keyboardIsISO: (NSEvent) -> Bool = InputCapture.isISOKeyboard

    /// One key, named both ways a host can be told it.
    struct HostKey: Hashable {
        let windowsKey: UInt16
        let scanCode: UInt16
    }

    /// The host key for a macOS key code, or nil for one with no PC key.
    static func hostKey(forMacKey code: UInt16, isISO: Bool) -> HostKey? {
        KeyboardMap.hostKey(forMacKey: code, isISO: isISO)
    }

    /// The kind of keyboard an event was typed on. The event says, for the
    /// keyboard that sent it, and a Mac can have an ANSI one built in and an
    /// ISO one plugged in; the last keyboard used stands in when it does not.
    static func isISOKeyboard(_ event: NSEvent) -> Bool {
        KBGetLayoutType(Int16(truncatingIfNeeded: keyboardType(of: event)))
            == PhysicalKeyboardLayoutType(kKeyboardISO)
    }

    /// The keyboard type an event names, or the last keyboard used's when it
    /// names none.
    private static func keyboardType(of event: NSEvent?) -> Int64 {
        if let fromEvent = event?.cgEvent?.getIntegerValueField(.keyboardEventKeyboardType),
           fromEvent > 0 {
            return fromEvent
        }
        return Int64(LMGetKbdType())
    }

    /// The packet for one key, in whichever form the host takes.
    /// `letter` goes only to a host that takes it, and only with a press.
    func keyPacket(_ key: HostKey, pressed: Bool, modifiers: SMTInput.Modifiers,
                   character: String? = nil, letter: UInt8? = nil) -> Data {
        if let letter, pressed, sendsScanCodes, sendsShortcutLetters {
            return SMTInput.shortcutKey(code: key.scanCode, letter: letter, modifiers: modifiers)
        }
        return sendsScanCodes
            ? SMTInput.scanKey(code: key.scanCode, pressed: pressed, modifiers: modifiers,
                               character: character)
            : SMTInput.key(code: key.windowsKey, pressed: pressed, modifiers: modifiers)
    }

    /// Whether keys go with this Mac's characters now: the host takes them,
    /// and the keys are being typed rather than played -- in Gaming mode, or
    /// with the mouse captured, a key is a control and goes by position.
    private var typesMacCharacters: Bool {
        sendsScanCodes && sendsKeyCharacters && Self.pointerMode != .gaming && !isPointerCaptured
    }

    /// The character to send with a key press, or nil to send the key by
    /// position alone.
    ///
    /// One code point a key typed, which is what a press can carry; a key that
    /// types several goes as text. Not with ⌘ or ⌃, which are shortcuts and go
    /// by position, or by `shortcutLetter`; not a plain space, Return, Tab, the arrows or
    /// anything else that is a key rather than a character -- though Space
    /// after a dead key types the accent itself, and that goes; not the
    /// keypad, whose keys
    /// the host presses as keypad keys. With ⌥, only ASCII punctuation: ⌥2 is
    /// the Spanish Mac's '@' and ⌥ç its '}', which are wanted, and '€'; but on a US Mac
    /// ⌥D is '∂' and ⌥Space a no-break space, where the PC wants Alt+D and
    /// Alt+Space. And a letter `isOptionLetter` says is the layout's own
    /// language's: the Polish Mac's ⌥A is 'ą', which has no other key.
    static func characterToSend(characters: String?, flags: NSEvent.ModifierFlags,
                                isOptionLetter: (String) -> Bool = { _ in false }) -> String? {
        guard flags.isDisjoint(with: [.command, .control, .numericPad]),
              let characters, characters != " ", characters.unicodeScalars.count == 1,
              let scalar = characters.unicodeScalars.first,
              !isControl(scalar), !(0xF700...0xF8FF).contains(scalar.value) else { return nil }
        if flags.contains(.option), scalar != "€",
           !(scalar.isASCII && CharacterSet.punctuationCharacters
                .union(.symbols).contains(scalar)),
           !isOptionLetter(characters) { return nil }
        return characters
    }

    /// The letter a key pressed with ⌘ or ⌃ is on this Mac, `a` to `z`, or nil
    /// to send the key by position alone.
    ///
    /// A letter without its case, which is Shift's to say and goes as Shift.
    /// Letters only: layouts disagree about which digits and punctuation need
    /// Shift, so "⌘/" by its character could be another shortcut there, or
    /// none. Not ñ or ф either, which are no shortcut's letter on a PC.
    ///
    /// Under ⌘ it is what the key types with ⌘ held, as macOS itself reads a
    /// shortcut: Russian, and Dvorak – QWERTY ⌘, type another letter then.
    /// ⌥ with it would type a symbol, so the key is asked about ⌘ alone. Under
    /// ⌃ the event's characters are control codes, and it is the key's own.
    static func shortcutLetter(characters: String?, ignoringModifiers: String?,
                               flags: NSEvent.ModifierFlags,
                               underCommand: () -> String?) -> UInt8? {
        let typed: String?
        if flags.contains(.command) {
            typed = flags.contains(.option) ? underCommand() : characters
        } else if flags.contains(.control) {
            typed = ignoringModifiers
        } else {
            return nil
        }
        guard let typed, typed.utf8.count == 1, let byte = typed.utf8.first else { return nil }
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"): return byte
        case UInt8(ascii: "A")...UInt8(ascii: "Z"): return byte + 0x20
        default: return nil
        }
    }

    /// Key codes already reported by `noteUnmapped`, so a held key says it once.
    private var reportedUnmappedKeys: Set<UInt16> = []

    /// Modifier keys need their own left/right virtual key codes, and each one
    /// maps to the flag whose transition announces it.
    struct ModifierKey {
        let macKeyCode: UInt16
        let windowsKeyCode: UInt16
        /// The same key by position, for a host that takes scan codes.
        let scanCode: UInt16
        /// The DEVICE-DEPENDENT mask for this specific physical key. The public
        /// flags (.shift, .control…) are shared by the left and right keys, so
        /// releasing one while the other is held reads as "still down" and
        /// would emit a key DOWN — leaving that key stuck on the host forever.
        let deviceMask: UInt

        var hostKey: HostKey { HostKey(windowsKey: windowsKeyCode, scanCode: scanCode) }
    }

    /// Command carries Windows Control, and nothing carries the Windows key.
    ///
    /// ⌘C and Ctrl+C are the same gesture on the two systems, so mapping ⌘ to the
    /// Windows key — which is what a literal position-for-position mapping gives
    /// — means every shortcut a Mac user knows does nothing, and the ones that do
    /// fire are the Start menu and the window-snapping overlay. Mapping it to
    /// Control instead makes copy, paste, undo, save, find and select-all
    /// universal, which is the whole point of the window looking native.
    ///
    /// The Windows key is then unreachable on purpose: there is no key left to
    /// put it on, and it is the one key whose whole job is to raise Windows' own
    /// shell over the top of the application being streamed.
    ///
    /// Mac Control keeps mapping to Windows Control too, so muscle memory from
    /// either side works. That makes two physical keys share one Windows key,
    /// which `modifierChanges` exists to handle.
    ///
    /// Left then right, family by family in `modifierFamilies`' order.
    static let modifierKeys: [ModifierKey] = [
        ModifierKey(macKeyCode: 0x38, windowsKeyCode: 0xA0, scanCode: 0x2A,
                    deviceMask: 0x0000_0002),  // L shift
        ModifierKey(macKeyCode: 0x3C, windowsKeyCode: 0xA1, scanCode: 0x36,
                    deviceMask: 0x0000_0004),  // R shift
        ModifierKey(macKeyCode: 0x3B, windowsKeyCode: 0xA2, scanCode: 0x1D,
                    deviceMask: 0x0000_0001),  // L ctrl
        ModifierKey(macKeyCode: 0x3E, windowsKeyCode: 0xA3, scanCode: 0xE01D,
                    deviceMask: 0x0000_2000),  // R ctrl
        ModifierKey(macKeyCode: 0x3A, windowsKeyCode: 0xA4, scanCode: 0x38,
                    deviceMask: 0x0000_0020),  // L alt
        ModifierKey(macKeyCode: 0x3D, windowsKeyCode: 0xA5, scanCode: 0xE038,
                    deviceMask: 0x0000_0040),  // R alt
        ModifierKey(macKeyCode: 0x37, windowsKeyCode: 0xA2, scanCode: 0x1D,
                    deviceMask: 0x0000_0008),  // L cmd → L ctrl
        ModifierKey(macKeyCode: 0x36, windowsKeyCode: 0xA3, scanCode: 0xE01D,
                    deviceMask: 0x0000_0010),  // R cmd → R ctrl
    ]

    /// Each modifier's shared flag, and the device bits of its left and
    /// right keys.
    private static let modifierFamilies: [(flag: UInt, left: UInt, right: UInt)] =
        zip([NSEvent.ModifierFlags.shift, .control, .option, .command],
            stride(from: 0, to: modifierKeys.count, by: 2)).map { flag, left in
            (flag.rawValue, modifierKeys[left].deviceMask, modifierKeys[left + 1].deviceMask)
        }

    /// The device bits of the two ⌘ keys.
    private static let commandBits = modifierFamilies[3].left | modifierFamilies[3].right
    /// The device bits of the two ⌥ keys.
    private static let optionBits = modifierFamilies[2].left | modifierFamilies[2].right
    /// Either key the PC has as Ctrl.
    private static let controlOrCommandBits = modifierFamilies[1].left | modifierFamilies[1].right
        | commandBits
    private static let shiftBits = modifierFamilies[0].left | modifierFamilies[0].right

    /// Which modifier keys an event's flags say are down, as device bits.
    ///
    /// The device bits name the key, left or right; the shared flag only says
    /// one of the two is down. An event that sets the flag without a device
    /// bit for it -- one made by software rather than by a keyboard -- is
    /// taken to hold whichever of the two was already known to be down, or
    /// else the left one. Without the flag, neither is down.
    static func heldModifierBits(_ flags: UInt, last: UInt) -> UInt {
        var held: UInt = 0
        for family in modifierFamilies where flags & family.flag != 0 {
            let both = family.left | family.right
            if flags & both != 0 {
                held |= flags & both
            } else if last & both != 0 {
                held |= last & both
            } else {
                held |= family.left
            }
        }
        return held
    }

    /// The modifier key events that take the host from `old` to `new`, both
    /// device bits from `heldModifierBits`: releases first, then presses, and
    /// each Windows key once.
    ///
    /// Control and Command both become Windows Control, so letting go of one
    /// while the other is held sends nothing. A key-up there would release a
    /// key the user is still pressing: the host drops out of Control
    /// mid-chord, and the next letter gets typed into the document instead of
    /// running the shortcut. The symmetric case matters less but is skipped
    /// for the same reason -- a second key-down for a key already down is
    /// noise.
    static func modifierChanges(from old: UInt, to new: UInt,
                                among keys: [ModifierKey]) -> [(key: ModifierKey, pressed: Bool)] {
        func held(_ bits: UInt) -> [UInt16: ModifierKey] {
            var result: [UInt16: ModifierKey] = [:]
            for key in keys where bits & key.deviceMask != 0 && result[key.windowsKeyCode] == nil {
                result[key.windowsKeyCode] = key
            }
            return result
        }
        let before = held(old), after = held(new)
        let ups = before.keys.sorted().filter { after[$0] == nil }.map { (before[$0]!, false) }
        let downs = after.keys.sorted().filter { before[$0] == nil }.map { (after[$0]!, true) }
        return ups + downs
    }

    /// Combinations that belong to SolStream rather than to the streamed
    /// application, and so are neither sent to the host nor swallowed here.
    ///
    /// Everything else carrying ⌘ goes to Windows and is *not* also acted on
    /// locally — otherwise ⌘F would toggle full screen on this Mac at the same
    /// moment it opened Find on the host. The reserved set is small and stated
    /// as a rule rather than a list of key codes: ⌘Q, because macOS reserves it
    /// and a user who wants out of the application should always get out, and
    /// anything with ⌃⌘, which is SolStream's own prefix. Control and Command
    /// both being Windows Control means ⌃⌘ costs the host nothing: it collapses
    /// to a Control the application never sees a letter for.
    ///
    /// Q by the letter the key types with ⌘ held, `characters`, not by where
    /// it sits: on a French keyboard the key at US Q's place is A, so ⌘A was
    /// kept from the PC and ⌘Q went to it as Ctrl+Q, closing the Windows app
    /// rather than this one. With ⌘ held, not without it: Russian, Greek and
    /// Dvorak – QWERTY ⌘ type a Latin q under Command at a key whose own
    /// letter is something else, and that is the ⌘Q AppKit sees. With no
    /// characters to go by, or none at all, the US position stands.
    ///
    /// And the shortcuts macOS gives every app's menus under 🌐: F for full
    /// screen, E for Emoji & Symbols, D for Dictation. They typed their letter
    /// into the Windows app. Only those three, and 🌐 alone with them: arrows,
    /// Home and the F-keys carry its flag always, and any other letter under a
    /// 🌐 held by accident is still typed. By position where the layout types
    /// no Latin letter, as macOS goes there; and in a game not at all: a finger
    /// that rests on 🌐, beside ⌃, must not take D from WASD.
    static func isReserved(keyCode: UInt16, flags: NSEvent.ModifierFlags,
                           characters: String? = nil, playing: Bool = false) -> Bool {
        if flags.contains(.function), flags.isDisjoint(with: [.command, .control, .option, .shift]) {
            if playing { return false }
            if let characters, let first = characters.unicodeScalars.first,
               first.isASCII || first.properties.name?.hasPrefix("LATIN") == true {
                return ["f", "e", "d"].contains(characters.lowercased())
            }
            return [0x03, 0x0E, 0x02].contains(keyCode)
        }
        guard flags.contains(.command) else { return false }
        if flags.contains(.control) { return true }
        // ⌘Q, and only on its own — ⇧⌘Q and ⌥⌘Q mean nothing here and belong to
        // whatever is being streamed.
        let isQ = characters.flatMap { $0.isEmpty ? nil : $0.lowercased() == "q" }
            ?? (keyCode == 0x0C)
        return isQ && !flags.contains(.shift) && !flags.contains(.option)
    }

    /// Counters that separate "AppKit never delivered the event" from
    /// "delivered but rejected", which are otherwise indistinguishable.
    public private(set) var mouseMovedSeen = 0
    public private(set) var positionsSent = 0
    /// Pointer events that landed outside the picture — the title bar, the
    /// letterbox, or anywhere else the key window hears about — and so were
    /// not sent. Without it "moved but nothing sent" reads as a fault.
    public private(set) var positionsOutside = 0
    /// Pointer events not sent because a game was reading raw motion and the
    /// mouse was not captured -- see `handleUncapturedOverGame`.
    public private(set) var withheldFromGame = 0

    /// What a scroll left over after rounding to whole Windows units, per
    /// axis. A trackpad reports fractions of a point, and rounding each event
    /// on its own threw slow scrolls away entirely.
    private var scrollResidual = CGPoint.zero
    /// ⇧⌃⌥⌘ as they were when the fingers last scrolled; see
    /// `coastGoesOn`. Nil until a scroll with fingers on it has been seen.
    private var scrollModifiers: NSEvent.ModifierFlags?
    /// What a pinch has moved since its last whole notch; see `pinchUnits`.
    private var pinchResidual: CGFloat = 0

    /// Non-modifier keys currently held, so they can be released on focus loss.
    /// The host hands key-down straight to SendInput, and Windows auto-repeats a
    /// key it never sees released — so a missed key-up repeats forever. The host
    /// releases everything it is holding when a session ends, which covers the
    /// session going away; this covers the window merely losing focus, which it
    /// does not.
    ///
    /// By macOS key code, as the host was told it: a key's release is sent the
    /// way its press was, whatever else is held by then. `chord` marks a key
    /// pressed while ⌘ was down -- see `releaseChordKeys`.
    private var heldKeys: [UInt16: (key: HostKey, chord: Bool, since: TimeInterval)] = [:]
    /// The clock of `since`, for the tests to set.
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    // MARK: The Mac's input method

    /// Hands a key to the Mac's input method -- Japanese, Chinese, Korean --
    /// and says whether it took it. Set by the window, whose view is the
    /// input method's client; nil leaves every key to the PC.
    public var inputMethodHandles: ((NSEvent) -> Bool)?
    /// Whether the input method has text it has not settled on yet.
    public var inputMethodComposing: (() -> Bool)?
    /// Offers the input method a key with which it may write its word another
    /// way, and says whether it did. If not, the word is as it was.
    public var inputMethodConverts: ((NSEvent) -> Bool)?
    /// Types what the input method is composing, as it stands, and tells the
    /// input method.
    public var settlesComposition: (() -> Void)?
    /// Whether the selected input method is a Korean one; as below.
    var inputMethodIsKorean: () -> Bool = { InputCapture.selected(language: "ko") }
    /// Or a Japanese one.
    var inputMethodIsJapanese: () -> Bool = { InputCapture.selected(language: "ja") }
    /// Whether a composing input method is selected; `inputMethodSelected`,
    /// other than in the tests, which cannot select one.
    var inputMethodIsSelected: () -> Bool = InputCapture.inputMethodSelected
    /// Asked when Return or Enter goes down with no modifier: presses the
    /// button of SolStream's own card, if one is up that a key may press,
    /// and says whether it did. Set by the window; nil leaves Return to the
    /// PC, as does false.
    public var pressesOwnButton: (() -> Bool)?
    /// Return, and Enter on the keypad.
    static let returnKeyCodes: Set<UInt16> = [0x24, 0x4C]

    /// Keys whose press went to AppKit as a SolStream shortcut, until they
    /// come up; see `handleKeyEvent`. One set for every stream window: ⌃⌘`
    /// moves the keyboard to another window with ` still held, and that
    /// window's capture would otherwise send its repeats and its release to
    /// the PC. A fresh press of the key takes it off, so nothing is held back
    /// for longer than the key is.
    private static var shortcutKeys: Set<UInt16> = []
    private var shortcutKeys: Set<UInt16> {
        get { Self.shortcutKeys }
        set { Self.shortcutKeys = newValue }
    }
    /// Keys whose press went to the input method: their release does too,
    /// not to the PC, which never saw them go down.
    private var keysAtInputMethod: Set<UInt16> = []

    /// Whether a key is physically down on this Mac right now, by macOS key
    /// code. Replaceable so the tests decide rather than the keyboard of the
    /// Mac running them.
    var isKeyPhysicallyDown: (UInt16) -> Bool = { HandsAtMac.isDown(key: $0) }

    /// `isKeyPhysicallyDown` has been seen to answer: it said a key was down
    /// while that key's own press was being handled. Until then its "up" is
    /// not taken at its word, because a macOS that puts the question behind
    /// a permission this app does not ask for answers "up" for every key --
    /// and believed, that would let go on the PC of keys the hand is still
    /// holding.
    private var keyStateAnswers = false
    /// Held keys the keyboard itself said were down, as they were pressed or
    /// repeated: only of these is its "up" believed by `releaseKeysLetGo`. A
    /// key held by software may never show there at all.
    private var keysSeenDown: Set<UInt16> = []
    /// When a move last looked at the held keys, by its event's clock.
    private var keysLookedAt: TimeInterval = 0

    /// Buttons currently down, for exactly the reason above. Capture stops the
    /// moment the window resigns key, so the matching mouse-up is never seen and
    /// the host is left holding the button — which on a desktop means a
    /// rubber-band selection or a drag that follows the cursor around forever.
    private var heldButtons: Set<SMTInput.MouseButton> = []

    public init() {}

    deinit {
        disableCapture()
        if let modeObserver { NotificationCenter.default.removeObserver(modeObserver) }
        for (index, observer) in lockObservers.enumerated() {
            if index == 0 {
                DistributedNotificationCenter.default().removeObserver(observer)
            } else {
                NSWorkspace.shared.notificationCenter.removeObserver(observer)
            }
        }
    }

    /// Attach to the view whose bounds define the input coordinate space.
    public func attach(to view: NSView) {
        self.targetView = view
    }

    /// Enable capture. Called when the window becomes key.
    ///
    /// Deliberately does NOT require the view to be in a window yet. It used to,
    /// and that was a second way to lose the pointer for good: `becomeKey` can
    /// arrive while the view is still being put into its window, and since the
    /// window is already key nothing calls this again — so capture never starts,
    /// silently, for the whole life of that window. The monitors are app-local
    /// and every handler already guards on `targetView`, so there is nothing
    /// here that a window is needed for.
    public func enableCapture() {
        readMouseSettings()
        guard !isCapturing else { return }
        isCapturing = true
        if modeObserver == nil {
            modeObserver = NotificationCenter.default.addObserver(
                forName: Self.pointerModeChanged, object: nil, queue: .main
            ) { [weak self] _ in
                guard let self else { return }
                self.sensitivity = CGFloat(Self.gamingSensitivity)
                self.readMouseSettings()
                // From here on the keys go past the input method: a word half
                // made is typed before them. In a dialog too, whose own mode
                // stays as it is.
                if Self.pointerMode == .gaming { self.settleComposition(under: self.modifierFlagsNow()) }
                // Desktop gives the mouse back; following switched on in a
                // menu does too. Asked of the pointer as it is, which is over
                // whatever control changed the setting, not the picture.
                self.apply(self.policy.wantsCapture(after: .reconsider,
                                                    self.moment(pointerInside: self.pointerCanBeTaken())),
                           because: "the mouse settings changed")
            }
        }
        installMonitors()
        if lockObservers.isEmpty {
            // The screen locking or the session switching away leaves the
            // window key, and the releases of whatever was held then go to the
            // lock screen. Release any captured gaming cursor and let go of
            // everything on the PC as it happens.
            let release: (Notification) -> Void = { [weak self] _ in
                self?.sessionLockedOrSlept()
            }
            lockObservers.append(DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil,
                queue: .main, using: release))
            lockObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.sessionDidResignActiveNotification, object: nil,
                queue: .main, using: release))
            lockObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.screensDidSleepNotification, object: nil,
                queue: .main, using: release))
        }
        syncCapsLock(to: HandsAtMac.modifiers.contains(.capsLock))
        // A game that already has its cursor hidden gets the mouse back as the
        // window comes forward, as one running on this Mac would -- if the
        // pointer is over the picture. Never after ⌃⌥, until a click.
        apply(policy.wantsCapture(after: .reconsider, moment(pointerInside: pointerCanBeTaken())),
              because: "the window became key with the PC's cursor hidden")
    }

    /// The screen locked, slept, or switched away while this window stayed key:
    /// give back any captured gaming cursor until clicked and release held input.
    func sessionLockedOrSlept() {
        if isCapturing, isPointerCaptured {
            releasePointerUntilClick("the screen locked or slept")
        }
        releaseHeldInput()
    }

    private func readMouseSettings() {
        mode = allowsPointerCapture ? Self.pointerMode : .desktop
        followsCursor = Self.followsHostCursor
    }

    /// Disable capture. Called when the window resigns key.
    public func disableCapture() {
        // Their releases will not be seen now; kept, one would later swallow
        // a release the PC needs.
        buttonsHeldBack.removeAll()
        guard isCapturing else { return }
        isCapturing = false
        // Anything kept back for the PC's focus goes first, so the releases
        // below follow the presses they let go of.
        focusAwaited = nil
        sendHeldForFocus()
        releasePointer("the window stopped being key")
        releaseHeldInput()
        removeMonitors()
        scrollResidual = .zero
        scrollModifiers = nil
        pinchResidual = 0
    }

    // MARK: - Monitors

    private func installMonitors() {
        keyboardMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .flagsChanged]
        ) { [weak self] event in
            // Returning nil consumes the event, which is the only way to stop a
            // keystroke doing something on this Mac *as well as* on the host.
            // Local monitors run ahead of menu key-equivalent matching, so a
            // combination swallowed here never reaches the main menu.
            (self?.handleKeyEvent(event) ?? false) ? nil : event
        }

        mouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                       .otherMouseDown, .otherMouseUp,
                       .mouseMoved, .leftMouseDragged, .rightMouseDragged,
                       .otherMouseDragged, .scrollWheel, .magnify, .swipe]
        ) { [weak self] event in
            self?.handleMonitoredEvent(event)
            return event
        }
    }

    private func removeMonitors() {
        if let monitor = keyboardMonitor {
            NSEvent.removeMonitor(monitor)
            keyboardMonitor = nil
        }
        if let monitor = mouseMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMonitor = nil
        }
    }

    // MARK: - Keyboard

    /// Whether a key goes to the Mac's input method rather than the PC.
    ///
    /// A key the input method settles a word with and then passes on --
    /// Korean's Return or arrow after a syllable -- comes back as not taken
    /// (`MetalView.handToInputMethod`), and goes on to the PC after the word.
    ///
    /// Keys go to the PC by position, typed with the PC's layout, which is
    /// right for every layout but the ones that are not a layout at all: a
    /// Japanese, Chinese or Korean input method turns several keys into one
    /// word, chosen from candidates. With one of those selected on the Mac,
    /// a key that types goes to it instead, and so does every key while it
    /// is composing -- Return to settle, Delete to take back, the arrows to
    /// pick a candidate. What it settles on reaches the PC as text
    /// (`sendText`). Keys that do not type, with nothing being composed, still
    /// go to the PC as keys: Return, Tab, the arrows, Escape. ⌘, ⌃ and ⌥
    /// chords do not go to the input method: one it has no use for comes back
    /// from AppKit as a control character typed over the word. But for the
    /// few with which Japanese writes the word another way, ⌃K in katakana,
    /// and those only where the view can take the attempt back.
    private func routeToInputMethod(_ event: NSEvent) -> Bool {
        if event.type == .keyUp {
            return keysAtInputMethod.remove(event.keyCode) != nil
        }
        guard let hand = inputMethodHandles, Self.pointerMode != .gaming, !isPointerCaptured,
              inputMethodIsSelected() else { return false }
        let composing = inputMethodComposing?() ?? false
        if composing, Self.isJapaneseConversion(event), inputMethodIsJapanese(),
           inputMethodConverts?(event) == true {
            keysAtInputMethod.insert(event.keyCode)
            followsDeadKey = false
            return true
        }
        // Not in gaming mode, where letters are controls, nor with ⌥ held,
        // which the PC has as Alt: Alt+F is a menu there, not a letter here.
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return false }
        // Space with nothing composed is the Space key, not the input
        // method's full-width space: it pauses a video, it is a game's jump.
        let typesWord = Self.typesCharacters(event) && event.keyCode != 0x31
        guard composing || typesWord, hand(event) else { return false }
        keysAtInputMethod.insert(event.keyCode)
        // The input method had the key, so no dead key is waiting for it.
        followsDeadKey = false
        accentWaits = false
        return true
    }

    /// ⌃ and nothing else with J, K, L, ; or ' (: on a Japanese keyboard):
    /// hiragana, katakana, Latin letters, and the narrow forms of the two.
    static func isJapaneseConversion(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection([.command, .control, .option, .shift]) == .control
            && ["j", "k", "l", ";", "'", ":"].contains(event.charactersIgnoringModifiers?.lowercased())
    }

    /// Whether the selected input source is an input method that composes,
    /// as opposed to a keyboard layout -- or an input method in a mode that
    /// types Latin letters straight, like Japanese's alphanumeric mode.
    static func inputMethodSelected() -> Bool {
        let type = inputSourceProperty(kTISPropertyInputSourceType) as? String
        let asciiCapable = (inputSourceProperty(kTISPropertyInputSourceIsASCIICapable) as? Bool) ?? true
        return type == (kTISTypeKeyboardInputMode as String) && !asciiCapable
    }

    static func selected(language: String) -> Bool {
        (inputSourceProperty(kTISPropertyInputSourceLanguages) as? [String])?.first == language
    }

    private static func inputSourceProperty(_ key: CFString) -> AnyObject? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return nil
        }
        return TISGetInputSourceProperty(source, key).map {
            Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue()
        }
    }

    /// Type the word being composed before a shortcut or a click acts on what
    /// is typed: ⌘Return sent a message without its last Korean syllable,
    /// which then went into the next one. As it stands, which is what a Mac
    /// app's own text does with it.
    private func settleComposition(under flags: NSEvent.ModifierFlags) {
        guard inputMethodComposing?() == true, inputMethodIsSelected(),
              let settlesComposition else { return }
        liftForText(from: flags)
        settlesComposition()
    }

    /// Let Ctrl and Alt go on the PC before text typed under a shortcut's own
    /// modifiers, which the PC has by now: with either held, a character is no
    /// longer text there. What comes next puts them down again.
    private func liftForText(from flags: NSEvent.ModifierFlags) {
        maskLayoutSwitch()
        syncModifiers(to: flags.subtracting([.command, .control, .option]))
        commandLifted = flags.contains(.command)
    }

    /// The keyboard is about to go to another app. A Korean syllable is a
    /// finished one that only waits to see whether the next key adds to it:
    /// it is typed. A Japanese or Chinese word half made is not one yet, and
    /// is left for the owner to drop.
    ///
    /// Not for another window of SolStream's, where the syllable is dropped as
    /// well: a dialog that opens on the PC has the keyboard there already and
    /// would be typed into, and a request to focus another window goes down
    /// another channel than the text and can overtake it.
    public func appIsLeaving() {
        guard isCapturing, inputMethodIsKorean() else { return }
        settleComposition(under: modifierFlagsNow())
    }

    /// Whether a key press types something: a letter, a digit, punctuation,
    /// a space -- not Return, Tab, Escape, an arrow or a function key.
    static func typesCharacters(_ event: NSEvent) -> Bool {
        guard let scalar = event.characters?.unicodeScalars.first else { return false }
        return !CharacterSet.controlCharacters.contains(scalar)
            && !(0xF700...0xF8FF).contains(scalar.value)
    }

    /// - Returns: true when the event went to the host and must not also act on
    ///   this Mac.
    ///
    /// Not private so the translation can be tested against real `NSEvent`s
    /// rather than against a restatement of the mapping table: what matters is
    /// the bytes a ⌘C actually puts on the wire.
    @discardableResult
    func handleKeyEvent(_ event: NSEvent) -> Bool {
        guard isCapturing else { return false }

        switch event.type {
        case .keyDown, .keyUp:
            // SolStream's own shortcuts are neither forwarded nor swallowed:
            // AppKit gets them exactly as it would if nothing were streaming.
            //
            // Except for a key the host already has down. Its repeats and its
            // release go to the host whatever is held with them by then: hold
            // W in a game, press ⌃⌘F for full screen, let go of W before ⌃⌘,
            // and W's release carries ⌃⌘ -- which made it a SolStream
            // shortcut, handed to AppKit, and W stayed held on the PC. A
            // repeat of it under ⌃⌘ would have reached the menu as ⌃⌘W, which
            // closes the window.
            let held = heldKeys[event.keyCode]
            guard held != nil
                    || !Self.isReserved(keyCode: event.keyCode, flags: event.modifierFlags,
                                        characters: event.characters,
                                        playing: Self.pointerMode == .gaming || isPointerCaptured)
            else {
                if event.type == .keyDown {
                    shortcutKeys.insert(event.keyCode)
                } else {
                    shortcutKeys.remove(event.keyCode)
                }
                return false
            }
            // The tail of a SolStream shortcut whose ⌃⌘ went up first -- ⌃⌘F,
            // F still held -- repeats with no modifiers, and would type "fff"
            // into the app. Only that key's repeats are dropped: every other
            // repeat of a key the PC does not hold is how it gets there.
            if held == nil, shortcutKeys.contains(event.keyCode) {
                if event.type == .keyUp { shortcutKeys.remove(event.keyCode) }
                if event.isARepeat || event.type == .keyUp { return true }
                shortcutKeys.remove(event.keyCode)
            }
            // Return, alone, presses the button of SolStream's own card when
            // the owner says one is up to be pressed: the stream has ended,
            // and Try Again had no key at all -- every key still went to a
            // PC that was no longer listening. Its repeats and its release
            // are dropped with it, as a shortcut's are.
            if held == nil, event.type == .keyDown, !event.isARepeat,
               Self.returnKeyCodes.contains(event.keyCode),
               event.modifierFlags.isDisjoint(with: Self.scrollModifierKeys),
               pressesOwnButton?() == true {
                shortcutKeys.insert(event.keyCode)
                return true
            }
            if held == nil, routeToInputMethod(event) { return true }
            if held == nil, event.type == .keyDown,
               !event.modifierFlags.isDisjoint(with: [.command, .control, .option]) {
                settleComposition(under: event.modifierFlags)
            }
            // A dead key, while this Mac's characters go with keys: AppKit
            // composes it with the next key, whose characters are then the é
            // itself. Sent by position, the PC would have composed with the
            // accent at that place on its own layout -- or typed a quote.
            if swallowedDeadKeys.contains(event.keyCode) {
                if event.isARepeat {
                    repeatDeadKey(event)
                    return true
                }
                swallowedDeadKeys.remove(event.keyCode)
                // A press anew is one of its own: under ⌘ macOS may never
                // deliver the release, and it would be swallowed too.
                if event.type == .keyUp { return true }
            }
            // With ⌥ only where that is how the layout types a symbol: a
            // German Mac's ⌥N is '~', but on a US Mac ⌥E is the PC's Alt+E.
            let isDead = held == nil && event.type == .keyDown && isDeadKey(event)
            //
            // After an ⌥ dead key that went to the PC it has that one's accent
            // on it. After one that waits here it types that, and with ⌥ held
            // it cannot do so as a key.
            var left = isDead ? pressAfter(event, accentWaits ? accentState : 0) : nil
            // The accent before it would have been typed: gone, with the layout
            // it was pressed on.
            if left?.types.isEmpty == false, (event.characters ?? "").isEmpty { left = pressAfter(event, 0) }
            let typesAccent = accentWaits && event.modifierFlags.contains(.option)
            if isDead, typesMacCharacters,
               (event.characters ?? "").isEmpty || followsDeadKey || typesAccent,
               event.modifierFlags.isDisjoint(with: [.command, .control]),
               !event.modifierFlags.contains(.option) || isOptionSymbolKey(event) {
                if typesAccent, let accent = event.characters { sendText(accent) }
                if event.modifierFlags.contains(.option) {
                    // The PC has Alt down and would see it come up alone.
                    syncModifiers(to: event.modifierFlags)
                    maskAltTap()
                }
                swallowedDeadKeys.insert(event.keyCode)
                // One that typed nothing left its accent, also where the layout,
                // switched since, has it type something.
                accentWaits = left.map {
                    $0.accentWaits || ((event.characters ?? "").isEmpty && !$0.types.isEmpty)
                } ?? true
                accentState = left?.state ?? 0
                followsDeadKey = false
                return true
            }
            let isOther = followsDeadKey && isNotOfItsKey(event)
            let fromProgram = isOther && !Self.mayBeComposed(event.characters)
            // Delete takes the waiting accent back. The PC never had it, and
            // would delete what was typed before.
            let accentWaited = accentWaits, stateBefore = accentState
            if event.type == .keyDown {
                // A dead key after another types the first one's accent, and
                // its own waits, if the layout has it so.
                accentWaits = accentWaited && isDead && left?.accentWaits ?? true
                // Held, one that went to the PC goes on composing here.
                accentState = held != nil && followsDeadKey
                    ? pressAfter(event, accentState)?.state ?? 0 : left?.state ?? 0
                if accentWaited, held == nil, event.keyCode == 0x33,
                   event.modifierFlags.isDisjoint(with: [.command, .control, .option]) {
                    keysSentAsText.insert(event.keyCode)
                    return true
                }
            }
            // One that went as text was never down on the PC. Its release put
            // Alt down there again, for ⌥ to let go of with nothing under it.
            if event.type == .keyUp, keysSentAsText.remove(event.keyCode) != nil, held == nil {
                return true
            }
            // A key already down on the host is let go of as it was pressed.
            // Anything else is first asked whether a key typed it at all --
            // except the key after a dead key, see `followsDeadKey`.
            let afterDeadKey = followsDeadKey && !fromProgram
            if event.type == .keyDown {
                // Its repeats leave an accent on the next key as it does.
                followsDeadKey = (isDead && !accentWaits && !accentWaited) || (followsDeadKey && held != nil)
            }
            var keyCode = event.keyCode
            // Space typed while ⌥ is still down from the dead key before it:
            // the accent, and the no-break space ⌥Space is. Only the first of
            // them was meant, and goes as a key does, with Alt lifted for it.
            //
            // A dead key that went to the PC left no accent here, though macOS
            // puts one on the next key all the same: on a US Mac ⌥N, P is
            // Alt+N, P, not "˜p".
            var characters = afterDeadKey && !isOther ? withoutAccent(event) : event.characters
            var isAccentAlone = false
            if event.modifierFlags.contains(.option), characters?.count == 2,
               characters?.last == "\u{A0}" {
                characters?.removeLast()
                isAccentAlone = true
            }
            // Return, Tab or an arrow types the accent, and does what it does.
            // Escape is to be rid of it.
            if accentWaited, held == nil, event.type == .keyDown, typesMacCharacters, event.keyCode != 0x35,
               event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
               let typed = event.characters, typed.unicodeScalars.count > 1,
               let last = typed.unicodeScalars.last,
               Self.isControl(last) || (0xF700...0xF8FF).contains(last.value) {
                sendText(String(typed.unicodeScalars.dropLast()))
                characters = String(last)
            }
            // An accent that did not combine with the key after it -- ´ then k
            // -- is two characters, and one key of a Hindi or Hebrew layout can
            // type a letter of two or three code points: a press carries one,
            // so they go as text. Not such a letter with ⌥, which is Alt and
            // the key, as ever: a Hebrew Mac's ⌥H.
            if held == nil, event.type == .keyDown, typesMacCharacters,
               event.modifierFlags.isDisjoint(with: [.command, .control]),
               let typed = characters, typed.count > 1
                || (typed.unicodeScalars.count > 1 && !event.modifierFlags.contains(.option)),
               typed.unicodeScalars.allSatisfy({ !Self.isControl($0)
                                                 && !(0xF700...0xF8FF).contains($0.value) }) {
                // Alt up first: ^[ is typed with ⌥ on a Spanish Mac, and under
                // Alt the PC takes a character for a menu's.
                syncModifiers(to: event.modifierFlags.subtracting(.option))
                sendText(typed)
                keysSentAsText.insert(event.keyCode)
                return true
            }
            // The character this Mac's layout typed, for the host to type: on
            // a press, or a repeat of a key that went down with one.
            // Or the letter a shortcut's key is on this Mac, the same way.
            var character: String?
            var letter: UInt8?
            if event.type == .keyDown {
                if held != nil {
                    // Held on into a game it goes by position: the PC would let
                    // Shift go for the character it was, at every repeat.
                    character = typesMacCharacters ? keyCharacters[event.keyCode] : nil
                    letter = typesMacCharacters ? keyLetters[event.keyCode] : nil
                    // What it types by now: ´ and then E held is "éee".
                    if character != nil, !afterDeadKey, event.modifierFlags.isDisjoint(with: [.command, .control]) {
                        // Dead by now, Shift or ⌥ having come or gone, whether
                        // it types nothing or the accent before.
                        if (characters ?? "").isEmpty || pressAlone(event)?.isDead == true {
                            (accentWaits, accentState) = (accentWaited, stateBefore)
                            repeatDeadKey(event)
                            return true
                        }
                        if characters == "\u{A0}", character != "\u{A0}", event.modifierFlags.contains(.option) {
                            character = " "
                        } else if !event.modifierFlags.contains(.option) {
                            character = characters == " " ? " "
                                : Self.characterToSend(characters: characters, flags: event.modifierFlags,
                                                       isOptionLetter: { _ in false }) ?? character
                        }
                    }
                } else if typesMacCharacters {
                    // By position, an accent no ASCII has would be Alt+Space,
                    // which opens the window's own menu on the PC.
                    character = isAccentAlone ? characters
                        : Self.characterToSend(characters: characters,
                                               flags: event.modifierFlags,
                                               isOptionLetter: { isOptionLetter($0, event) })
                    if sendsShortcutLetters {
                        letter = Self.shortcutLetter(
                            // Not with an accent from before on it.
                            characters: afterDeadKey || accentWaited
                                ? charactersUnderCommand(event) : event.characters,
                            ignoringModifiers: event.charactersIgnoringModifiers,
                            flags: event.modifierFlags,
                            underCommand: { charactersUnderCommand(event) })
                    }
                }
            }
            if character == nil, held == nil, !(afterDeadKey && event.type == .keyDown) {
                switch keyOrigin(of: event) {
                case .key:
                    break
                case .standIn(let code):
                    keyCode = code
                case .text(let text):
                    // Nothing was pressed on the host, so a release has
                    // nothing to let go of.
                    if event.type == .keyDown { sendText(text) }
                    return true
                }
            }
            guard let key = held?.key ?? Self.hostKey(forMacKey: keyCode,
                                                      isISO: keyboardIsISO(event)) else {
                noteUnmapped(event.keyCode)
                return false
            }
            // The modifiers this key is typed with, as the event says they
            // are, before the key itself: see `syncModifiers`.
            let hadOption = lastDeviceFlags & Self.optionBits != 0
            syncModifiers(to: event.modifierFlags)
            let pressed = event.type == .keyDown
            // A release puts nothing under an Alt that goes down for it.
            if !pressed, !hadOption { maskAltTap() }
            if pressed {
                modifiersAlone = false
                if isKeyPhysicallyDown(event.keyCode) {
                    keyStateAnswers = true
                    keysSeenDown.insert(event.keyCode)
                }
                // macOS does not reliably deliver the key-up for a key released
                // while ⌘ is still held, and a key-down the host never sees
                // released auto-repeats forever. Which keys were part of a ⌘
                // chord is recorded here so they can be let go when ⌘ is.
                heldKeys[event.keyCode] = (key, held?.chord
                                                ?? event.modifierFlags.contains(.command),
                                            held?.since ?? now())
                keyCharacters[event.keyCode] = character
                keyLetters[event.keyCode] = letter
            } else {
                keysSeenDown.remove(event.keyCode)
                heldKeys[event.keyCode] = nil
                keyCharacters[event.keyCode] = nil
                keyLetters[event.keyCode] = nil
            }
            emit(keyPacket(key, pressed: pressed,
                           modifiers: Self.modifiers(from: event.modifierFlags),
                           character: character, letter: letter))
            // Everything that reached the host is consumed. The window is a
            // Windows application as far as the keyboard is concerned, so ⇥ must
            // not move focus around our own view tree and Space must not press
            // whichever control AppKit happens to think is focused.
            return true

        case .flagsChanged:
            // A modifier press and release both arrive as .flagsChanged; which
            // it was is only knowable by diffing against the previous state —
            // and it must be diffed against the device-dependent bit for this
            // exact key, not the shared .shift/.control/... flag.
            let flags = event.modifierFlags
            if event.keyCode == Self.capsLockKeyCode {
                syncCapsLock(to: flags.contains(.capsLock))
            }
            // ⌃⌥ lets a captured mouse go -- the chord VMware and Parallels
            // taught everyone, and one no game binds on its own. Still
            // forwarded below: the host must see the modifiers come up again.
            if isPointerCaptured,
               flags.intersection([.control, .option, .command, .shift]) == [.control, .option] {
                apply(policy.wantsCapture(after: .releaseChord, moment(pointerInside: true)),
                      because: "⌃⌥")
            }
            let isOptions = event.keyCode == 0x3A || event.keyCode == 0x3D
            let hadOption = lastDeviceFlags & Self.optionBits != 0
            syncModifiers(to: flags, optionsOwnEvent: isOptions)
            // Put back after text that was typed without it, by another
            // modifier: there may be nothing under it before it comes up.
            if !isOptions, !hadOption { maskAltTap() }
            // ⌘ may have been let go of on the PC before, by a program's key
            // without it, and a key let go of since was not said to be.
            if event.keyCode == 0x37 || event.keyCode == 0x36, !flags.contains(.command) {
                releaseChordKeys()
            }
            // Never swallowed: AppKit tracks modifier state from these, and a
            // window that stops seeing them is one that thinks ⌘ is still down
            // long after it was let go.
            return false

        default:
            return false
        }
    }

    // MARK: - Text that no key typed

    /// The last key pressed typed nothing: a dead key, waiting for the next
    /// key to say what it makes -- ´ then e making é.
    ///
    /// That next key is always sent as a key, whatever its text. The dead key
    /// itself went to the PC by position, and the PC's layout is composing
    /// with it; the next key's text may be the Mac's composed é, which no
    /// single key types, and sent as text it would land beside the PC's own
    /// ´ instead of finishing it. By position, the PC composes it the way
    /// its layout does.
    private var followsDeadKey = false

    /// A dead key's press types nothing yet but still names its key: its
    /// `charactersIgnoringModifiers` is the accent, or the letter under ⌥.
    /// A posted event with no text at all names nothing, and is not one --
    /// counted as one, it would send the program's next character by
    /// position, as the A key.
    static func isDeadKeyPress(characters: String?, ignoringModifiers: String?) -> Bool {
        (characters ?? "").isEmpty && !(ignoringModifiers ?? "").isEmpty
    }

    /// Whether a press is a dead key's. The layout is asked where the event
    /// does not say: with another accent waiting a dead key types that one, and
    /// an event may come without the name of its key.
    private func isDeadKey(_ event: NSEvent) -> Bool {
        if Self.isDeadKeyPress(characters: event.characters,
                               ignoringModifiers: event.charactersIgnoringModifiers) { return true }
        guard (event.characters ?? "").isEmpty || followsDeadKey || accentWaits else { return false }
        return pressAlone(event)?.isDead ?? false
    }

    /// Whether what comes after a dead key is not what its key types, with the
    /// accent on it or without: a program's, most often.
    private func isNotOfItsKey(_ event: NSEvent) -> Bool {
        keyOrigin(of: event) != .key && pressAfter(event, accentState)?.types != event.characters
    }

    /// Or a letter that the layout, switched since, does not compose any more.
    /// It goes with its key either way.
    private static func mayBeComposed(_ characters: String?) -> Bool {
        characters?.count == 1 && characters?.utf8.allSatisfy { $0 < 0x80 } == false
    }

    /// A dead key held down that waits here: from the second on it types the
    /// accent before it, and one may be left waiting.
    private func repeatDeadKey(_ event: NSEvent) {
        guard typesMacCharacters, event.modifierFlags.isDisjoint(with: [.command, .control]) else { return }
        let typed = event.characters ?? ""
        var left = pressAfter(event, accentWaits ? accentState : 0)
        // Not what was typed: its own accent is the one before it, then.
        if left?.types != typed, let own = pressAfter(event, 0) { left = pressAfter(event, own.state) }
        // Nor that: nothing is known to wait, and Delete is the PC's.
        accentWaits = left.map { $0.accentWaits && $0.types == typed } ?? typed.isEmpty
        accentState = left?.state ?? 0
        if !typed.isEmpty { sendText(typed) }
        // Also for one that typed nothing: Alt would come up alone.
        if event.modifierFlags.contains(.option) {
            syncModifiers(to: event.modifierFlags)
            maskAltTap()
        }
    }

    /// What a key types with no dead key before it.
    private func withoutAccent(_ event: NSEvent) -> String? {
        // A program's own, where its key would have typed the accent as well.
        if let typed = event.characters, typed == event.charactersIgnoringModifiers,
           pressAfter(event, accentState)?.types != typed { return typed }
        if let alone = pressAlone(event) { return alone.types }
        let plain = event.charactersIgnoringModifiers
        // Shift is in it already, and Caps Lock is not.
        guard event.modifierFlags.contains(.capsLock), let upper = plain?.uppercased(),
              upper.unicodeScalars.count == 1 else { return plain }
        return upper
    }

    /// Where a key event's character came from.
    enum KeyOrigin: Equatable {
        /// A key: sent by position, as every key typed on a keyboard is.
        case key
        /// No key, but a character a key exists for -- Return, Tab, Delete,
        /// Escape -- which is sent as that key, by its Mac key code.
        case standIn(UInt16)
        /// No key: the text itself is sent, and the PC types it as it is.
        case text(String)
    }

    /// Whether a key event came from a key, or only carries text.
    ///
    /// Software can post a key event that names no real key: it sets the
    /// event's text and leaves the key code at 0, which is the A key. An
    /// automation tool typing "echo Hello" into the window did exactly that,
    /// and since keys go by position, every letter reached the PC as A. The
    /// Character Viewer can do the same for a window that is not a text view.
    ///
    /// The test is whether the key could have typed the text: what the key
    /// types on this Mac's keyboard layout, with and without Shift, Caps Lock
    /// and Option, against the event's `charactersIgnoringModifiers`, which
    /// for a real key the system works out from that same layout with Shift
    /// alone. A real key always matches one of them; a posted event carries
    /// whatever text it was given, and an event's text is the one thing a
    /// keystroke made by software has to get right. Other signals were
    /// weighed and are not used. Where an event came from says nothing that
    /// can be relied on: its source state is whatever the poster chose, HID
    /// included, and its process ID is that of every program that remaps keys
    /// as well -- and a remapper's keys, which carry real key codes, must go
    /// by position like any other. Testing only key code 0 against "a" would
    /// miss the A key's place on AZERTY or a Cyrillic layout, and any poster
    /// that picks another code.
    ///
    /// Left as keys whatever their text: anything held with ⌘ or ⌃, so every
    /// shortcut stays a key, by position or by its letter; an event with no text, which is
    /// every dead key's press and every test before this one; the arrows and
    /// function keys, whose text is private-use code points no layout table
    /// gives; and anything the layout cannot be asked about. A control
    /// character no key could have typed is the key that types it -- an
    /// automation tool's "\r" is Return -- or, failing that, left alone.
    ///
    /// `keyTypes` is asked only when the answer depends on it, and returns
    /// everything the key types on the layout, or nil when it cannot say.
    static func keyOrigin(characters: String?, flags: NSEvent.ModifierFlags,
                          keyTypes: () -> Set<String>?) -> KeyOrigin {
        guard flags.isDisjoint(with: [.command, .control]),
              let characters, !characters.isEmpty else { return .key }
        let scalars = characters.unicodeScalars
        if scalars.contains(where: { (0xF700...0xF8FF).contains($0.value) }) { return .key }
        guard let typed = keyTypes(), !typed.isEmpty, !typed.contains(characters) else {
            return .key
        }
        if scalars.count == 1, let code = standInKey(for: scalars[scalars.startIndex]) {
            return .standIn(code)
        }
        if scalars.contains(where: isControl) { return .key }
        return .text(characters)
    }

    /// `keyOrigin` for an event, with this Mac's keyboard layout.
    private func keyOrigin(of event: NSEvent) -> KeyOrigin {
        Self.keyOrigin(characters: event.charactersIgnoringModifiers,
                       flags: event.modifierFlags) { [keyTypes] in
            keyTypes(event.keyCode, event)
        }
    }

    /// Everything a key types on the keyboard layout in use. Replaceable so
    /// the tests do not depend on the layout of the Mac that runs them.
    var keyTypes: (UInt16, NSEvent) -> Set<String>? = {
        InputCapture.charactersOnLayout(keyCode: $0, event: $1)
    }

    /// What a key types on the current keyboard layout with each state of
    /// Shift, Caps Lock and Option, dead keys given as their own character;
    /// nil when the layout has no table to ask.
    static func charactersOnLayout(keyCode: UInt16, event: NSEvent?) -> Set<String>? {
        layout(for: event)?.characters(keyCode)
    }

    /// The layout in use, on the keyboard an event was typed on.
    private static func layout(for event: NSEvent?) -> MacLayout? {
        MacLayout.current(keyboardType: UInt32(truncatingIfNeeded: keyboardType(of: event)))
    }

    /// Whether a dead key pressed with ⌥ is the layout's only way to a symbol:
    /// see `MacLayout.symbolOfOptionDeadKey`. Replaceable for the tests, as
    /// `keyTypes` is.
    var isOptionSymbolKey: (NSEvent) -> Bool = { event in
        InputCapture.layout(for: event)?.symbolOfOptionDeadKey(
            event.keyCode, shift: event.modifierFlags.contains(.shift)) != nil
    }

    /// Whether a character typed with ⌥ is a letter of the layout's language:
    /// see `MacLayout.isOptionLetter`. Replaceable for the tests.
    var isOptionLetter: (String, NSEvent) -> Bool = { character, event in
        InputCapture.layout(for: event)?.isOptionLetter(character) ?? false
    }

    /// The Mac key that types a control character, for one no key typed.
    static func standInKey(for scalar: Unicode.Scalar) -> UInt16? {
        switch scalar {
        case "\r", "\n", "\u{03}": return 0x24  // Return
        case "\t": return 0x30                  // Tab
        case "\u{08}", "\u{7F}": return 0x33    // Delete, which is Backspace
        case "\u{1B}": return 0x35              // Escape
        default: return nil
        }
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
    }

    /// Send text that no key typed: the Character Viewer, dictation, or an
    /// event `keyOrigin` found carried only text.
    ///
    /// As characters, which the host types with KEYEVENTF_UNICODE whatever
    /// its layout -- the way every host on SMT/1 has taken them. A line break
    /// and a tab go as Return and Tab instead, since a Windows application
    /// acts on those keys and may ignore the bare characters; other control
    /// characters are dropped. A character comes complete, and under Ctrl or Alt
    /// it is a shortcut or a menu's, so the PC lets go of those first. It can
    /// have them still: the Character Viewer takes the release of the ⌃⌘Space
    /// that opened it.
    public func sendText(_ text: String) {
        guard isCapturing, onInput != nil else { return }
        if lastDeviceFlags & (Self.controlOrCommandBits | Self.optionBits) != 0 {
            liftForText(from: modifierFlagsNow())
        }
        let send = emit
        var run = String.UnicodeScalarView()
        func flush() {
            guard !run.isEmpty else { return }
            SMTInput.text(String(run)).forEach(send)
            run.removeAll()
        }
        var previous: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            defer { previous = scalar }
            if let code = Self.standInKey(for: scalar) {
                // \r\n is one line break.
                if scalar == "\n", previous == "\r" { continue }
                flush()
                guard let key = Self.hostKey(forMacKey: code, isISO: false) else { continue }
                let state = Self.modifiers(from: modifierFlagsNow())
                send(keyPacket(key, pressed: true, modifiers: state))
                send(keyPacket(key, pressed: false, modifiers: state))
            } else if !Self.isControl(scalar), !(0xF700...0xF8FF).contains(scalar.value) {
                run.append(scalar)
            }
        }
        flush()
    }

    /// Say, once per key code, that a key was dropped instead of sent.
    ///
    /// `KeyboardMap` covers every key a Mac or PC keyboard plugged into one
    /// sends, but not the ones nothing on a PC corresponds to -- fn, the media
    /// keys when they arrive as keys at all -- nor any a future keyboard adds.
    /// Anything missing from it is handed back to AppKit and never reaches the
    /// host, and from the user's side of the picture that is indistinguishable
    /// from the streamed application ignoring the key — a dead key, with
    /// nothing in any log to say so. This does not map anything; it only turns
    /// a silent drop into a line naming the macOS key code, which is the one
    /// fact needed to add it. Once per code, because a key held down repeats
    /// and the report is worth no more the hundredth time.
    private func noteUnmapped(_ keyCode: UInt16) {
        guard reportedUnmappedKeys.insert(keyCode).inserted else { return }
        let hex = String(keyCode, radix: 16, uppercase: true)
        Log.warning("[input] macOS key code 0x\(hex) is not in the key map,"
                    + " so it was not sent to the host")
    }

    static let capsLockKeyCode: UInt16 = 0x39
    static let windowsCapsLock: UInt16 = 0x14  // VK_CAPITAL
    static let scanCapsLock: UInt16 = 0x3A

    /// Which host this capture's keys go to, so the guess below is kept per
    /// PC rather than shared by every one this Mac has streamed from.
    public var hostName = ""

    /// Whether an event handed to `onInput` now reaches a running session.
    /// Set by the owner; until a session has started, events are dropped.
    public var acceptsInput: () -> Bool = { true }

    /// What this Mac last told each host its Caps Lock is, for a host that
    /// predates scan codes and so can only be sent presses. Shared by every
    /// window on a host, because it has one keyboard state. Windows starts
    /// with it off, which is the assumption until something is sent.
    static var hostCapsLock: [String: Bool] = [:]

    /// Bring the host's Caps Lock to `on`.
    ///
    /// Caps Lock is a toggle on Windows — one press and release flips it — and
    /// the letters are sent as plain key codes, so without this a Mac typing
    /// with Caps Lock on produced lower case on the PC. Called from the Caps
    /// Lock `.flagsChanged`, when capture starts, which covers it being
    /// switched while another application had the keyboard, and when a
    /// session starts.
    ///
    /// A host that takes scan codes is told the STATE, as Caps Lock's own key
    /// carrying the Caps Lock bit, and every key after it carries the bit too:
    /// the host presses its Caps Lock only when its own differs, so nothing on
    /// this side has to guess, and a lost event is put right by the next key.
    ///
    /// An older host can only be sent a press, on top of a guess at its state.
    /// The guess is moved only for a press that reached a running session: it
    /// used to be moved first, so a stream opened with Caps Lock on -- the
    /// window takes the keyboard before the session is running, and the press
    /// went nowhere -- left the PC typing lower case, and every later press
    /// flipped both sides and kept them inverted.
    func syncCapsLock(to on: Bool) {
        guard onInput != nil else { return }
        let send = emit
        if sendsScanCodes {
            let state: SMTInput.Modifiers = on ? [.capsLock] : []
            send(SMTInput.scanKey(code: Self.scanCapsLock, pressed: true, modifiers: state))
            send(SMTInput.scanKey(code: Self.scanCapsLock, pressed: false, modifiers: state))
            return
        }
        guard on != (Self.hostCapsLock[hostName] ?? false), acceptsInput() else { return }
        Self.hostCapsLock[hostName] = on
        send(SMTInput.key(code: Self.windowsCapsLock, pressed: true, modifiers: []))
        send(SMTInput.key(code: Self.windowsCapsLock, pressed: false, modifiers: []))
    }

    /// The modifiers held on this Mac right now. Replaceable so the tests
    /// decide rather than the keyboard of the Mac running them.
    var modifierFlagsNow: () -> NSEvent.ModifierFlags = { HandsAtMac.modifiers }

    /// A session has just started, or restarted, under this capture: events
    /// sent before it were dropped. Brings the host's Caps Lock and modifiers
    /// into line if this window has the keyboard.
    ///
    /// The host holds nothing at the start of a session -- one that ended
    /// let go of everything it held -- so what this side remembers it being
    /// told is forgotten first. Remembered, a Shift held across a restart was
    /// never pressed on the new session: every event said Shift, nothing
    /// changed, and the PC typed lower case until Shift was pressed again.
    /// Forgotten, what is still held is pressed, and nothing else is sent: no
    /// release, and on a first start with nothing held, nothing at all.
    ///
    /// The same goes for keys and buttons. Forgotten and not pressed again, a
    /// drag across a restart lost the rest of itself -- every later drag
    /// event and the release were dropped as belonging to no press -- and a
    /// key held in a game stopped on the PC while the hand still held it. So
    /// each one the old session was given that is still physically down is
    /// pressed again: a key only once the keyboard has been seen to answer
    /// (`keyStateAnswers`), since a key it wrongly calls held would be
    /// pressed on the PC with nothing ever to release it.
    public func inputBecameLive() {
        pointerHeldBack = false
        guard isCapturing else { return }
        // Anything still kept back for the PC's focus is dropped, not sent.
        // It was made for the session that has gone: the owner has already
        // pointed `onInput` at the new one, so sending it now would hand the
        // new session the click's press, and the press below would follow it
        // -- down, down, up, which the PC can read as a double-click. What
        // that click still holds is pressed below, once, like anything else
        // held across the restart.
        focusAwaited = nil
        heldForFocus = nil
        let keys = heldKeys
        let letters = keyLetters
        let characters = keyCharacters
        let buttons = heldButtons
        forgetHostState()
        let flags = modifierFlagsNow()
        syncCapsLock(to: flags.contains(.capsLock))
        syncModifiers(to: flags)
        pressAgain(keys: keys, letters: letters, characters: characters, buttons: buttons,
                   modifiers: Self.modifiers(from: flags))
    }

    /// Press on a new session what the old one was given and the hand still
    /// holds. A button goes where the PC's pointer already is: the cursor is
    /// the PC's own, and was left by the old session wherever the drag had
    /// taken it. A shortcut's key goes with its letter again, if the new
    /// session's host takes one: by position, ⌘A held across a restart would
    /// be the Ctrl+Q the letter is there to avoid. And a key that typed with
    /// its character: ñ held on a Spanish Mac went on as the PC's own ';'.
    private func pressAgain(keys: [UInt16: (key: HostKey, chord: Bool, since: TimeInterval)],
                            letters: [UInt16: UInt8],
                            characters: [UInt16: String],
                            buttons: Set<SMTInput.MouseButton>,
                            modifiers: SMTInput.Modifiers) {
        if keyStateAnswers {
            for code in keys.keys.sorted() where isKeyPhysicallyDown(code) {
                guard let held = keys[code] else { continue }
                heldKeys[code] = (held.key, held.chord, now())
                let letter = typesMacCharacters && sendsShortcutLetters ? letters[code] : nil
                keyLetters[code] = letter
                let character = typesMacCharacters ? characters[code] : nil
                keyCharacters[code] = character
                emit(keyPacket(held.key, pressed: true, modifiers: modifiers,
                               character: character, letter: letter))
            }
        }
        let down = buttonsPressedNow()
        for button in buttons.sorted(by: { $0.rawValue < $1.rawValue })
        where down & Self.pressedMask(of: button) != 0 {
            heldButtons.insert(button)
            emit(SMTInput.mouseButton(button, pressed: true))
        }
        let pressed = heldKeys.count + heldButtons.count
        if pressed > 0 {
            Log.info("[input] pressed \(pressed) key(s) and button(s) still held on the new session")
        }
    }

    /// The PC has let go of all it held for this Mac, after hearing nothing
    /// from it for some seconds, and hears it again: press what the hand still
    /// holds. The session is the same one, so unlike in `inputBecameLive`
    /// nothing is forgotten. A key pressed or let go of just now may have
    /// reached the PC after it let go, and must be let go of there as ever.
    ///
    /// No button: a drag that was cut short would start anew, on whatever is
    /// under the pointer by now.
    public func hostLetGo() {
        guard isCapturing else { return }
        let flags = modifierFlagsNow()
        syncModifiers(to: flags)
        let modifiers = Self.modifiers(from: flags)
        // Control and Command are one key on the PC.
        var pressed: Set<UInt16> = []
        for key in Self.modifierKeys where lastDeviceFlags & key.deviceMask != 0
            && pressed.insert(key.windowsKeyCode).inserted {
            emit(keyPacket(key.hostKey, pressed: true, modifiers: modifiers))
        }
        // What they were held for has been and gone: let go of now, Alt is no
        // tap, nor are Ctrl and Shift, which switch the keyboard layout.
        maskAltTap()
        if modifiers.isSuperset(of: [.control, .shift]), !modifiers.contains(.alt) {
            pressMaskKey(under: [.control, .shift])
        }
        guard keyStateAnswers else { return }
        for code in heldKeys.keys.sorted() {
            guard let held = heldKeys[code] else { continue }
            // One held by software may never have shown on the keyboard.
            let down = !keysSeenDown.contains(code) || isKeyPhysicallyDown(code)
            // Pressed this lately, its press is still being carried and gets
            // there by itself: again, it was V pasted twice.
            if down, now() - held.since < Self.carriedFor { continue }
            emit(keyPacket(held.key, pressed: down, modifiers: modifiers,
                           character: down ? keyCharacters[code] : nil,
                           letter: down ? keyLetters[code] : nil))
            guard !down else { continue }
            heldKeys[code] = nil
            keysSeenDown.remove(code)
            keyCharacters[code] = nil
            keyLetters[code] = nil
        }
    }

    /// How long a key's last word is sure to be carried to a PC that hears
    /// nothing: `MediaClient.owedNanos`, less what the PC takes off for a
    /// packet on its way (silent_client.h) and a little more.
    static let carriedFor: TimeInterval = 4.7

    /// A button's bit in `NSEvent.pressedMouseButtons`: the left is 0, the
    /// right 1, and the rest by AppKit's button number.
    static func pressedMask(of button: SMTInput.MouseButton) -> Int {
        switch button {
        case .left: return 1 << 0
        case .right: return 1 << 1
        case .middle: return 1 << 2
        case .extra1: return 1 << 3
        case .extra2: return 1 << 4
        }
    }

    /// What a move or a drag can say: that a modifier is no longer held.
    ///
    /// Its release can go to another app -- Spotlight or Raycast taking the
    /// keyboard over ⌘Space, without this window ever resigning key -- and
    /// with only the mouse moving after, nothing sent it: a captured game
    /// stayed crouched on Ctrl, and Alt let go at the next click opened the
    /// menu bar. Releases only: the monitor is app-wide, and a modifier held
    /// in another SolStream window must not be pressed on the PC by a move.
    private func releaseModifiersLetGo(_ flags: NSEvent.ModifierFlags) {
        let held = Self.heldModifierBits(flags.rawValue, last: lastDeviceFlags)
        guard held != lastDeviceFlags, held & ~lastDeviceFlags == 0 else { return }
        syncModifiers(to: flags)
    }

    /// The same for any other key: W held in a game, Mission Control opened
    /// with a swipe, and W let go of there. Its release goes to the Dock, this
    /// window need never resign key, and the character walked on until W was
    /// pressed again. A move is the first thing to say the hand is back, and
    /// asks the keyboard, a few times a second at most.
    private func releaseKeysLetGo(at time: TimeInterval) {
        guard !keysSeenDown.isEmpty, abs(time - keysLookedAt) >= 0.25 else { return }
        keysLookedAt = time
        for code in keysSeenDown.sorted() where !isKeyPhysicallyDown(code) {
            keysSeenDown.remove(code)
            keyCharacters[code] = nil
            keyLetters[code] = nil
            guard let held = heldKeys.removeValue(forKey: code) else { continue }
            emit(keyPacket(held.key, pressed: false, modifiers: Self.modifiers(from: modifierFlagsNow())))
            Log.info("[input] let go of a key on the PC that was let go of outside this window")
        }
    }

    /// Bring the host's modifier keys to what `flags` says is held, sending
    /// only what changed.
    ///
    /// Called for every modifier change, and also for every key and every
    /// click, with the flags that event carries. A modifier's own
    /// `.flagsChanged` is not always seen: local monitors miss what a nested
    /// tracking loop takes -- hold ⌥, open a menu in the menu bar, let go of
    /// ⌥ there -- and a modifier already held when the window took the
    /// keyboard sent nothing at all. Either way the host was left with Alt
    /// held, or without the Shift the letter was typed with, until that key
    /// was pressed again. Every event says what is really held, so the next
    /// one puts it right.
    /// - Parameter optionsOwnEvent: the event is a ⌥ key's own. ⌥ found up by
    ///   any other was let go of somewhere else, with who knows what pressed
    ///   under it there: no tap of Alt.
    private func syncModifiers(to flags: NSEvent.ModifierFlags, optionsOwnEvent: Bool = false) {
        let held = Self.heldModifierBits(flags.rawValue, last: lastDeviceFlags)
        if !optionsOwnEvent, held & Self.optionBits == 0 { maskAltTap() }
        // Not ⌃⇧, which may be meant to switch it, nor in a game. With ⌘ gone
        // from ⌃⇧⌘, what is left is ⌃⇧ all the same.
        if held & Self.commandBits == 0 || held & Self.shiftBits == 0,
           lastDeviceFlags & Self.commandBits != 0, Self.pointerMode != .gaming, !isPointerCaptured {
            maskLayoutSwitch()
        }
        if held != lastDeviceFlags {
            let modifiers = Self.modifiers(from: flags)
            for change in Self.modifierChanges(from: lastDeviceFlags, to: held,
                                               among: Self.modifierKeys) {
                if change.pressed { modifiersAlone = true }
                emit(keyPacket(change.key.hostKey, pressed: change.pressed,
                                   modifiers: modifiers))
            }
        }
        let wasOnPC = lastDeviceFlags & Self.commandBits != 0
        let isUpThere = (commandLifted || wasOnPC) && !flags.contains(.command)
        // Held on here all the same, for a program's key without it: what was
        // under it is let go of now, and again once it is up here.
        commandLifted = isUpThere && modifierFlagsNow().contains(.command)
        lastDeviceFlags = held
        if isUpThere, wasOnPC || !commandLifted {
            releaseChordKeys()
        }
    }

    /// ⌘ is up on the PC alone, for text typed under it: a key let go of here
    /// before ⌘ is still to be let go of there. See `liftForText`.
    private var commandLifted = false

    /// A virtual key code Windows leaves unassigned: no program acts on it.
    private static let maskKey: UInt16 = 0xE8

    /// With Alt down on the PC, press and let go of a key that does nothing.
    ///
    /// Windows takes Alt going down and coming up with nothing between as a
    /// tap of Alt, which puts the keyboard on the window's menu bar: the next
    /// letters typed there pick menus. What came between may have been this
    /// Mac's own -- ⌥Space for a launcher, ⌥⇥, a click on the menu bar -- or
    /// a dead key kept back, and the PC saw nothing of it.
    private func maskAltTap() {
        if lastDeviceFlags & Self.optionBits != 0 { pressMaskKey(under: .alt) }
    }

    /// The same for Ctrl and Shift, which with nothing pressed under them
    /// switch the PC to its next keyboard layout, where it has several. macOS
    /// keeps the 4 of ⇧⌘4 and the Tab of ⇧⌘⇥, so that is what the PC saw.
    private func maskLayoutSwitch() {
        if modifiersAlone, lastDeviceFlags & Self.controlOrCommandBits != 0, lastDeviceFlags & Self.shiftBits != 0 {
            pressMaskKey(under: [.control, .shift])
        }
    }

    /// No key has gone to the PC since a modifier last went down there.
    private var modifiersAlone = false

    private func pressMaskKey(under modifiers: SMTInput.Modifiers) {
        modifiersAlone = false
        for pressed in [true, false] {
            emit(SMTInput.key(code: Self.maskKey, pressed: pressed, modifiers: modifiers))
        }
    }

    /// Let go of anything pressed during a ⌘ chord, now that ⌘ itself is up.
    ///
    /// Belt and braces against the one macOS behaviour that would leave a key
    /// stuck down on the host: key-up delivery while Command is held. If the
    /// key-ups did arrive there is nothing here to release.
    ///
    /// The same goes for a key pressed BEFORE ⌘ and let go of while it was
    /// held, which is not a chord key: so any other key the host still has
    /// down that this Mac's keyboard says is up is let go of too -- once the
    /// keyboard has been seen to say, see `keyStateAnswers`. One still
    /// physically held is left alone, and its own release will follow.
    ///
    /// A chord key the keyboard says is still held is left alone as well.
    /// They were all let go of, which in a game that crouches on ⌘ stopped
    /// the character walking: hold ⌘, hold W, let go of ⌘ while still
    /// walking, and W was up on the PC until macOS repeated it -- or for good,
    /// with key repeat off.
    private func releaseChordKeys() {
        for code in heldKeys.filter({ $0.value.chord }).keys.sorted() {
            if keyStateAnswers, isKeyPhysicallyDown(code) {
                heldKeys[code]?.chord = false
                continue
            }
            guard let held = heldKeys.removeValue(forKey: code) else { continue }
            emit(keyPacket(held.key, pressed: false, modifiers: []))
        }
        guard keyStateAnswers else { return }
        for code in heldKeys.keys.sorted() where !isKeyPhysicallyDown(code) {
            guard let held = heldKeys.removeValue(forKey: code) else { continue }
            emit(keyPacket(held.key, pressed: false, modifiers: []))
        }
    }

    /// Release everything still held when focus leaves. Without this the host
    /// keeps the key down — and Windows auto-repeats a key it never sees
    /// released, so a single missed key-up types forever.
    private func releaseHeldInput() {
        for held in heldKeys.values {
            emit(keyPacket(held.key, pressed: false, modifiers: []))
        }
        for button in heldButtons {
            emit(SMTInput.mouseButton(button, pressed: false))
        }
        maskAltTap()
        maskLayoutSwitch()
        // Deduplicated: Control and Command share a Windows key code, so a hand
        // holding both would otherwise send two ups for it.
        var released: Set<UInt16> = []
        for key in Self.modifierKeys where (lastDeviceFlags & key.deviceMask) != 0 {
            guard released.insert(key.windowsKeyCode).inserted else { continue }
            emit(keyPacket(key.hostKey, pressed: false, modifiers: []))
        }
        forgetHostState()
    }

    /// Forget every key, button and modifier the host was told is down: it
    /// has just been let go of them, or a new session holds none.
    private func forgetHostState() {
        buttonsHeldBack.removeAll()
        heldKeys.removeAll()
        keysSeenDown.removeAll()
        keyCharacters.removeAll()
        keyLetters.removeAll()
        swallowedDeadKeys.removeAll()
        heldButtons.removeAll()
        lastDeviceFlags = 0
        commandLifted = false
        followsDeadKey = false
        accentWaits = false
        modifiersAlone = false
    }

    /// The modifier bitmask that rides along with a key event.
    ///
    /// Command reports as Control, matching the key codes: a packet that said
    /// "Control is not down" while sending Control's key code would describe a
    /// keyboard nobody is holding. `.meta` is never set — that bit means the
    /// Windows key, which no key on this Mac can reach. Caps Lock is its
    /// state, which a host taking scan codes matches its own to.
    static func modifiers(from flags: NSEvent.ModifierFlags) -> SMTInput.Modifiers {
        var result: SMTInput.Modifiers = []
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.control) || flags.contains(.command) { result.insert(.control) }
        if flags.contains(.option) { result.insert(.alt) }
        if flags.contains(.capsLock) { result.insert(.capsLock) }
        return result
    }

    // MARK: - Mouse

    /// Pointer events dropped because a resize was in progress. Reported with
    /// the rest of the input counters, so a pause that never ended is visible
    /// rather than deduced.
    ///
    /// Pointer input pauses while the macOS window frame is dragged: the user
    /// is resizing the window, not working in the application, and the pointer
    /// sitting on the host window's own edge while both sides are being
    /// resized makes the host start a resize of its own on top of ours.
    ///
    /// Asked of AppKit's `inLiveResize` on every event rather than remembered.
    /// A flag set from `windowWillStartLiveResize` and cleared from
    /// `windowDidEndLiveResize` used to be the gate, and AppKit does not
    /// guarantee that pair: a drag ended any other way left the pointer dead
    /// for the rest of the window's life, with the video still perfect and not
    /// one line in any log to say why.
    public private(set) var droppedWhileResizing: UInt64 = 0

    /// Emit one absolute pointer position from a unit point inside the picture,
    /// through the same crop, guard and canvas mapping a real mouse move uses.
    ///
    /// For `--test-input`, which proves the pointer end to end on the path every
    /// real session uses.
    @discardableResult
    public func sendUnitPosition(x: Double, y: Double) -> Bool {
        guard let source = sourceRect, let canvas = canvasSize,
              canvas.width > 0, canvas.height > 0 else { return false }
        sendCanvasPoint(unit: CGPoint(x: x, y: y), source: source, canvas: canvas)
        return true
    }

    /// A press, told apart from every other: which, and when.
    private struct Press: Equatable {
        let type: NSEvent.EventType
        let timestamp: TimeInterval
        let number: Int
    }

    /// The last press the monitor saw, and the last press handled, so each
    /// press is sent once.
    private var lastMonitoredPress: Press?
    private var lastHandledPress: Press?

    private static let buttonDowns: Set<NSEvent.EventType> =
        [.leftMouseDown, .rightMouseDown, .otherMouseDown]
    private static let drags: Set<NSEvent.EventType> =
        [.leftMouseDragged, .rightMouseDragged, .otherMouseDragged]

    private static func press(_ event: NSEvent) -> Press? {
        guard buttonDowns.contains(event.type) else { return nil }
        return Press(type: event.type, timestamp: event.timestamp, number: event.eventNumber)
    }

    /// What the mouse monitor does with an event. Not private so the tests
    /// can stand in for the monitor.
    ///
    /// Everything but the left button's press is handled here. That press
    /// waits for the stream view, because AppKit hands the view a left press
    /// only when it has not made the press the start of a resize or a move
    /// of the window -- and only AppKit knows where that is. The window has
    /// no visible border, and the band it resizes from lies over the edge of
    /// the picture, wider at the rounded corners: a press there that went to
    /// the PC was followed by a resize that swallowed its release, and the
    /// PC held the left button down -- every move a drag, a console's
    /// QuickEdit selection freezing its output. Guessing the band from here
    /// missed part of it.
    func handleMonitoredEvent(_ event: NSEvent) {
        if let press = Self.press(event) { lastMonitoredPress = press }
        guard event.type != .leftMouseDown else { return }
        guard !heldBackByOwnUI(event) else { return }
        handleMouseEvent(event)
    }

    /// Whether a point in the window is over the Mac's own controls drawn on
    /// the picture -- the status card -- rather than the PC's. The left button
    /// reaches the card through AppKit, and is stopped in `handleViewPress`
    /// when the card hands it on; this monitor sees every other button and
    /// the wheel by window, not by view: a right-click or a scroll over
    /// "Waiting for video" went on to the PC application under it.
    public var isOverOwnUI: ((NSPoint) -> Bool)?

    /// Buttons whose press was kept from the PC: their drags and release go
    /// with them. A release alone is not harmless -- Windows opens a context
    /// menu on the right button's release.
    private var buttonsHeldBack: Set<Int> = []

    private func heldBackByOwnUI(_ event: NSEvent) -> Bool {
        // This window's events only -- the monitor is the app's, and another
        // window's point means nothing against this card -- and not while the
        // mouse is captured, when the point is where capture froze it, not
        // where the game's pointer is.
        guard event.window == nil || event.window === targetView?.window,
              !isPointerCaptured else { return false }
        switch event.type {
        case .rightMouseDown, .otherMouseDown:
            guard isOverOwnUI?(event.locationInWindow) == true else {
                // A press that goes to the PC: its release must too, whatever
                // an earlier press of this button left behind.
                buttonsHeldBack.remove(event.buttonNumber)
                return false
            }
            buttonsHeldBack.insert(event.buttonNumber)
            return true
        case .rightMouseDragged, .otherMouseDragged:
            return buttonsHeldBack.contains(event.buttonNumber)
        case .rightMouseUp, .otherMouseUp:
            return buttonsHeldBack.remove(event.buttonNumber) != nil
        case .scrollWheel, .swipe, .magnify:
            return isOverOwnUI?(event.locationInWindow) == true
        default:
            return false
        }
    }

    /// A press the stream view was handed: every left press that is a click
    /// in the picture, and any other press the monitor did not see.
    ///
    /// A press the monitor did not see is the one that made the window key.
    /// The monitor is installed when the window becomes key -- and a click on
    /// a window that is not key makes it key on the way to the view, after
    /// the monitors have already been run. So the click that brought the
    /// window forward never reached the PC: the first digit typed into
    /// Calculator on the PC was lost, every time the window was clicked into.
    /// The view now takes that first click (`acceptsFirstMouse`) and hands
    /// it here, and a click on a stream window does in the PC application
    /// what it would on a Mac tool window: focus and click at once. In gaming
    /// mode that click takes the mouse, if a click would, and goes no
    /// further: a click that only meant "this window" must not fire in a
    /// game.
    public func handleViewPress(_ event: NSEvent) {
        guard let press = Self.press(event), press != lastHandledPress else { return }
        lastHandledPress = press
        let monitored = press == lastMonitoredPress
        // The monitor has already sent the other buttons' presses.
        guard event.type == .leftMouseDown || !monitored else { return }
        // A press on the status card comes here too: nothing in the card
        // takes it, so AppKit passes it up to the stream view, and it went on
        // to the PC application under the card. Its release finds no button
        // held and sends nothing. Not while the mouse is captured, when the
        // point is where capture froze it and the click is the game's.
        if !isPointerCaptured, isOverOwnUI?(event.locationInWindow) == true { return }
        // AppKit makes a window key for a left press alone. Any other goes to
        // the view and leaves the keyboard where it was, so a right-click on
        // a stream window behind another did nothing at all, however often.
        // On the PC the menu it opens belongs to the window in front.
        if !isCapturing, event.type != .leftMouseDown {
            pressToBringForward = event
            bringForward()
            return
        }
        handleMouseEvent(event, firstMouse: !monitored)
    }

    /// A press of another button than the left on a window that is not key,
    /// kept until the window has been made key and the PC asked to focus its
    /// own. At once, unless another app was in front.
    private var pressToBringForward: NSEvent?

    /// How long that press is worth making: later, the hand has moved on.
    static let pressStaysGood: TimeInterval = 1

    /// Make this window key, and this app the one in front. Replaceable
    /// because a test's window cannot become key.
    lazy var bringForward: () -> Void = { [weak self] in
        guard let window = self?.targetView?.window, window.canBecomeKey else { return }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        window.makeKeyAndOrderFront(nil)
    }

    /// Make the press that brought the window forward, now that it is.
    private func makePressThatBroughtForward() {
        guard let press = pressToBringForward else { return }
        pressToBringForward = nil
        guard isCapturing,
              ProcessInfo.processInfo.systemUptime - press.timestamp < Self.pressStaysGood else {
            return
        }
        // The left button has been pressed since: that is the click wanted.
        guard buttonsPressedNow() & Self.pressedMask(of: .left) == 0 else { return }
        handleMouseEvent(press, firstMouse: true)
        // Let go of while the window was coming forward, with no monitor yet
        // to see it.
        if let button = button(for: press), buttonsPressedNow() & Self.pressedMask(of: button) == 0 {
            releaseStrandedButtons("the click was over before the window was key")
        }
    }

    /// A scroll the stream view was handed. The monitor has sent those of the
    /// window with the keyboard; this is for one without it, which on a Mac
    /// scrolls under the pointer like any other.
    ///
    /// The PC turns the wheel over whatever its pointer is on, whichever
    /// window has its keyboard too -- as Windows is set unless somebody
    /// changed it -- and the streamed windows of the capture display do not
    /// overlap there. Its keyboard is the other window's, so nothing is said
    /// here of modifiers: with ⌃, ⌥ or ⌘ held the scroll is not sent, rather
    /// than sent as a plain one. Nor while a button is down, which is a drag
    /// in the other window that moving the PC's pointer would drag away, nor
    /// while a game anywhere has the mouse, or would take the pointer's move
    /// for the player turning round: see `handleUncapturedOverGame`.
    public func handleViewScroll(_ event: NSEvent) {
        guard !isCapturing, onInput != nil, !pointerHeldBack, acceptsInput(),
              let view = targetView, Self.pointerHolder == nil, buttonsPressedNow() == 0,
              Self.pointerMode != .gaming || !(gameReadsMotion || ownerReadsMotion()),
              event.modifierFlags.isDisjoint(with: [.control, .option, .command]),
              isOverOwnUI?(event.locationInWindow) != true,
              !view.inLiveResize, !(view.window?.inLiveResize ?? false),
              sendPosition(for: event, in: view) else { return }
        sendWheel(event, deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY)
    }

    // MARK: - The click that brings the window forward, and the PC's focus

    /// How long the click that made the window key waits for the PC to focus
    /// its window before it is sent anyway, so input never stalls on a slow
    /// or lost answer. Not private so the tests can shorten it.
    var focusWait: TimeInterval = 0.3

    /// The focus request the PC has not answered yet, by number; nil once it
    /// has, or the wait for it is over.
    private var focusAwaited: UInt64?
    private var focusRequests: UInt64 = 0

    /// What was kept back behind the click that made the window key, in the
    /// order it was made; nil while nothing is.
    private var heldForFocus: [Data]?

    /// The owner has just asked the PC to focus this window. Returns the
    /// number to hand to `focusSettled` when the PC answers.
    ///
    /// The focus goes down the agent channel and the click down the media
    /// channel, and nothing orders the two: the click that brought the window
    /// forward could reach the PC first, and land in whatever Windows
    /// application had the foreground before -- the same coordinates, the
    /// wrong application. So that click, and everything after it, is kept
    /// back until the PC has answered, or `focusWait` has passed.
    public func focusRequested() -> UInt64 {
        focusRequests &+= 1
        let request = focusRequests
        focusAwaited = request
        DispatchQueue.main.asyncAfter(deadline: .now() + focusWait) { [weak self] in
            guard let self, self.focusAwaited == request else { return }
            if self.heldForFocus != nil {
                Log.info("[input] the PC had not focused its window after"
                         + " \(Int(self.focusWait * 1000)) ms; the click went anyway")
            }
            self.focusSettled(request)
        }
        makePressThatBroughtForward()
        return request
    }

    /// The PC has answered focus request `request`, or the wait for it is
    /// over: what was kept back goes, in order. An answer to an older request
    /// changes nothing.
    public func focusSettled(_ request: UInt64) {
        guard focusAwaited == request else { return }
        focusAwaited = nil
        sendHeldForFocus()
    }

    private func sendHeldForFocus() {
        guard let held = heldForFocus else { return }
        heldForFocus = nil
        held.forEach { onInput?($0) }
    }

    /// Every packet leaves through here, so one kept back is never overtaken.
    /// Anything emitted while the PC is still being asked to focus is held
    /// until the answer arrives, not only mouse clicks: a Caps-Lock sync or a
    /// key typed before the first click must land in the focused window too.
    private func emit(_ packet: Data) {
        if focusAwaited != nil {
            if heldForFocus == nil {
                heldForFocus = []
            }
            heldForFocus?.append(packet)
        } else {
            onInput?(packet)
        }
    }

    /// Let go on the PC of every button it still holds: AppKit's resize
    /// loop, or anything else, took the release the monitor needed.
    ///
    /// Called when a live resize ends, and on a move with no button down on
    /// this Mac: a safety net under `handleMonitoredEvent`, for a release
    /// lost after a press the PC was given -- a resize AppKit begins
    /// anyway, a tracking loop of anything else's.
    public func releaseStrandedButtons(_ reason: String) {
        guard !heldButtons.isEmpty else { return }
        for button in heldButtons.sorted(by: { $0.rawValue < $1.rawValue }) {
            emit(SMTInput.mouseButton(button, pressed: false))
        }
        Log.info("[input] let go of \(heldButtons.count) button(s) on the PC (\(reason))")
        heldButtons.removeAll()
    }

    /// The Mac's buttons held right now. Replaceable so the tests decide
    /// rather than the mouse of the Mac running them.
    var buttonsPressedNow: () -> Int = { HandsAtMac.buttons }

    /// Not private so the packets a click or a move produces can be tested
    /// against real `NSEvent`s, as `handleKeyEvent`'s are.
    func handleMouseEvent(_ event: NSEvent, firstMouse: Bool = false) {
        guard isCapturing, let view = targetView else { return }
        // The monitor is application-wide, so with two streamed windows open a
        // click on the other one arrives here too — and converted into THIS
        // view's coordinates it lands somewhere arbitrary on the host. A button
        // already held is the exception: its release must always get through,
        // or the host is left with a button stuck down.
        if let window = event.window, window !== view.window {
            switch event.type {
            case .leftMouseUp, .rightMouseUp, .otherMouseUp:
                releaseButton(event)
            default:
                break
            }
            return
        }
        if view.inLiveResize || (view.window?.inLiveResize ?? false) {
            droppedWhileResizing &+= 1
            return
        }
        // Every path a move or drag takes below, captured or over a game or
        // not the PC's at all, is one that may follow a release sent elsewhere.
        if Self.drags.contains(event.type) || event.type == .mouseMoved {
            releaseModifiersLetGo(event.modifierFlags)
            releaseKeysLetGo(at: event.timestamp)
        }

        if event.type == .mouseMoved, !heldButtons.isEmpty, buttonsPressedNow() == 0 {
            releaseStrandedButtons("a move with no button down")
        }
        // A drag whose press the PC was not given -- one that began a resize
        // or a move of the window, or was made outside the picture -- is not
        // the PC's either, and nor is its release, below.
        if !isPointerCaptured, heldButtons.isEmpty, Self.drags.contains(event.type) {
            return
        }
        if firstMouse, mode == .gaming, isPointerCaptured { return }
        if isPointerCaptured {
            handleCapturedPointer(event, in: view)
            return
        }
        if mode == .gaming {
            if takesPointer(on: event, in: view, deliversClick: !firstMouse) { return }
            if gameReadsMotion {
                handleUncapturedOverGame(event)
                return
            }
        }

        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if event.type == .mouseMoved { mouseMovedSeen += 1 }
            // A drag follows the pointer out of the window; a bare move does not,
            // so letting go of the mouse outside leaves the host cursor exactly
            // where the drag left it.
            sendPosition(for: event, in: view, clampToEdge: !heldButtons.isEmpty)

        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            // Position first: Windows clicks wherever the pointer currently is.
            // And only click at all if that position landed inside the picture.
            // The monitor is application-wide, so it also sees clicks on the
            // title bar, the quality pill and the status overlay -- all outside
            // the video -- and those used to reach the host as clicks at
            // whatever coordinate the pointer was last moved to.
            guard sendPosition(for: event, in: view) else { return }
            pressButton(event)

        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            releaseButton(event, positionIn: view)

        case .scrollWheel:
            // Position first, and only scroll at all if that position landed
            // inside the picture — exactly as for a button, and for the same
            // reason. The monitor is application-wide, so it also sees the wheel
            // turned over the title bar, the quality pill and the status
            // overlay, and every one of those used to scroll the streamed
            // application instead of doing nothing. Sending the position first
            // matters here beyond the check: the host injects the wheel with
            // SendInput, and Windows delivers a wheel event to whatever window
            // is under the cursor, so the pointer has to be where the wheel was
            // turned before the wheel arrives.
            guard sendPosition(for: event, in: view) else { return }
            sendWheel(event)

        case .magnify:
            // Over the picture, like the wheel, and there for the same reason:
            // the zoom goes to the window under the pointer.
            guard sendPosition(for: event, in: view) else { return }
            sendPinch(event)

        case .swipe:
            guard let button = Self.button(forSwipe: event.deltaX),
                  sendPosition(for: event, in: view) else { return }
            settleComposition(under: event.modifierFlags)
            syncModifiers(to: event.modifierFlags)
            emit(SMTInput.mouseButton(button, pressed: true))
            emit(SMTInput.mouseButton(button, pressed: false))

        default:
            break
        }
    }

    /// Whether the Edit menu can act on what is streamed here: this window
    /// has the keyboard, and a running stream to send to. Not over the card
    /// of a stream that has ended, whose PC may still be sending.
    public var takesEditCommands: Bool {
        isCapturing && onInput != nil && !pointerHeldBack && acceptsInput()
    }

    /// Press on the PC the shortcut an Edit menu item stands for.
    ///
    /// Ctrl, and Shift for Redo, are put down only if the PC is not holding
    /// them already -- ⌘ is Ctrl there -- and let go straight after, as for a
    /// pinch: neither is recorded as held, so a key the hand is really on is
    /// never let go of under it.
    ///
    /// The letter goes by virtual key, which every host takes, rather than by
    /// position; see `EditCommand.windowsKey`.
    public func send(_ command: EditCommand) {
        guard takesEditCommands else { return }
        settleComposition(under: modifierFlagsNow())
        // The menu's own tracking loop takes the release of a modifier let go
        // of over it, so what is held now is said first, as before a click.
        // ⌥, and ⇧ where it is not wanted, are said to be up even if held:
        // VoiceOver's keys are ⌃⌥, and Ctrl+Alt+V is not Paste. The next
        // event that carries one puts it back.
        var flags = modifierFlagsNow().subtracting(.option)
        if !command.needsShift { flags.subtract(.shift) }

        var modifiers = Self.modifiers(from: flags)
        var pressed: [HostKey] = []
        func press(_ key: HostKey, as modifier: SMTInput.Modifiers) {
            modifiers.insert(modifier)
            emit(keyPacket(key, pressed: true, modifiers: modifiers))
            pressed.append(key)
        }
        let control = Self.modifierKeys[2].hostKey
        // Ctrl before ⌥ comes up: Alt pressed and let go of with nothing in
        // between opens the application's menu bar, which then has the letter.
        if lastDeviceFlags & Self.controlOrCommandBits == 0,
           flags.isDisjoint(with: [.control, .command]) {
            press(control, as: .control)
        }
        syncModifiers(to: flags)
        if pressed.isEmpty, lastDeviceFlags & Self.controlOrCommandBits == 0 {
            press(control, as: .control)
        }
        if command.needsShift, !flags.contains(.shift) {
            press(Self.modifierKeys[0].hostKey, as: .shift)
        }
        emit(SMTInput.key(code: command.windowsKey, pressed: true, modifiers: modifiers))
        emit(SMTInput.key(code: command.windowsKey, pressed: false, modifiers: modifiers))
        let after = Self.modifiers(from: flags)
        for key in pressed.reversed() {
            emit(keyPacket(key, pressed: false, modifiers: after))
        }
    }

    /// A trackpad pinch, as Windows applications zoom: the wheel with Ctrl
    /// held. Browsers, Office, Explorer, image viewers and maps all take it.
    /// Ctrl is pressed around the wheel only if it is not held already -- by
    /// ⌃ or by ⌘, which the PC has as Ctrl -- and let go straight after, so
    /// nothing else typed meanwhile is a Ctrl chord.
    private func sendPinch(_ event: NSEvent) {
        sendPinch(magnification: event.magnification, phase: event.phase,
                  modifierFlags: event.modifierFlags)
    }

    /// Pinch-to-zoom body, factored out so tests can feed magnification and
    /// modifier state directly without a live trackpad event.
    func sendPinch(magnification: CGFloat, phase: NSEvent.Phase,
                   modifierFlags: NSEvent.ModifierFlags) {
        // A new pinch starts from nothing: what the last one left, whether
        // its end was seen here or not, is not this one's.
        if phase.contains(.began) { pinchResidual = 0 }
        let pinch = Self.pinchUnits(magnification: magnification, residual: pinchResidual)
        pinchResidual = phase.contains(.ended) || phase.contains(.cancelled)
            ? 0 : pinch.residual
        guard pinch.units != 0 else { return }
        settleComposition(under: modifierFlags)
        syncModifiers(to: modifierFlags)
        let control = Self.modifierKeys[2].hostKey
        let held = lastDeviceFlags & Self.controlOrCommandBits != 0
        // With the Mac's Caps Lock as it is: a host that takes scan codes
        // sets its own Caps Lock to match every press, Ctrl's included.
        let modifiers = Self.modifiers(from: modifierFlags)
        // One notch per wheel message, for the applications that zoom a step
        // per message whatever its size.
        let step = pinch.units > 0 ? 120 : -120
        if !held { emit(keyPacket(control, pressed: true, modifiers: modifiers.union(.control))) }
        for _ in 0..<(abs(pinch.units) / 120) {
            emit(SMTInput.scroll(amount: step))
        }
        if !held { emit(keyPacket(control, pressed: false, modifiers: modifiers)) }
    }

    /// A pinch's magnification in Windows wheel units, in whole notches, with
    /// what rounding left over. A pinch to twice the size is a magnification
    /// of about 1; one notch for every 0.12 of it is the step most Windows
    /// applications zoom by, so the zoom keeps up with the fingers. Whole
    /// notches, because some applications zoom a step per wheel message
    /// whatever its size, and a stream of small ones zoomed far too fast.
    ///
    /// What was left over is dropped when the pinch turns round, as for the
    /// wheel: carried, it held back the first notch the other way.
    static func pinchUnits(magnification: CGFloat, residual: CGFloat)
        -> (units: Int, residual: CGFloat) {
        let movement = magnification * 1000
        let carried = movement * residual < 0 ? 0 : residual
        let total = movement + carried
        let notches = (total / 120).rounded(.towardZero)
        return (Int(notches) * 120, total - notches * 120)
    }

    /// Press a button on the host, with the modifiers it was pressed with: a
    /// Shift-click is a Shift-click only if the host has Shift.
    private func pressButton(_ event: NSEvent) {
        guard let button = button(for: event) else { return }
        settleComposition(under: event.modifierFlags)
        syncModifiers(to: event.modifierFlags)
        heldButtons.insert(button)
        emit(SMTInput.mouseButton(button, pressed: true))
    }

    /// Release a button on the host -- only one it was told is down, since a
    /// lone release is not something to hand an application. Given a view,
    /// the position goes first.
    private func releaseButton(_ event: NSEvent, positionIn view: NSView? = nil) {
        guard let button = button(for: event), heldButtons.remove(button) != nil else { return }
        if let view { sendPosition(for: event, in: view) }
        emit(SMTInput.mouseButton(button, pressed: false))
    }

    private func sendWheel(_ event: NSEvent) {
        // With the modifiers as they are now: a ⌃ or ⌘ whose release went to
        // the lock screen or a menu is still down on the PC, and every
        // scroll after it would be Ctrl+wheel -- a zoom.
        syncModifiers(to: event.modifierFlags)
        let coast = Self.coastGoesOn(phase: event.phase, momentumPhase: event.momentumPhase,
                                     modifiers: event.modifierFlags, scrolledWith: scrollModifiers)
        scrollModifiers = coast.scrolledWith
        // Dropped whole: what it would have left over is not carried either.
        guard coast.sends else { return }
        // macOS turns Shift and a mouse wheel into a horizontal scroll before
        // the app sees it. Windows leaves that to the app -- a game's sprint
        // and weapon wheel, a spreadsheet's own Shift+wheel -- so a wheel's
        // turn goes as the wheel it was, with Shift held.
        var deltaX = event.scrollingDeltaX
        var deltaY = event.scrollingDeltaY
        if event.modifierFlags.contains(.shift), !event.hasPreciseScrollingDeltas,
           deltaY == 0, deltaX != 0 {
            deltaY = deltaX
            deltaX = 0
        }
        sendWheel(event, deltaX: deltaX, deltaY: deltaY)
    }

    private func sendWheel(_ event: NSEvent, deltaX: CGFloat, deltaY: CGFloat) {
        let wheel = Self.wheelUnits(deltaX: deltaX,
                                    deltaY: deltaY,
                                    precise: event.hasPreciseScrollingDeltas,
                                    residual: scrollResidual)
        scrollResidual = wheel.residual
        if wheel.vertical != 0 { emit(SMTInput.scroll(amount: wheel.vertical)) }
        if wheel.horizontal != 0 { emit(SMTInput.horizontalScroll(amount: wheel.horizontal)) }
    }

    /// The modifiers that change what a turn of the wheel means on the PC.
    static let scrollModifierKeys: NSEvent.ModifierFlags = [.shift, .control, .option, .command]

    /// Whether a scroll event is sent, and the modifiers the fingers last
    /// scrolled with, for the next one.
    ///
    /// A trackpad or a Magic Mouse goes on scrolling after the fingers have
    /// left it, and macOS stamps each of those events with the modifiers held
    /// as it is made, not as the scroll began. Flick a page and reach for ⌘F
    /// while it coasts, and the rest of the coast reached the PC as Ctrl and
    /// the wheel: a zoom, several steps of it. So a coast is sent only while
    /// ⇧⌃⌥⌘ are as they were when the fingers left; pressing or letting go of
    /// one ends it, as far as the PC is concerned.
    ///
    /// A coast whose scroll was never seen -- begun before the window had the
    /// keyboard -- is measured against its own first event. A wheel mouse has
    /// neither phase, and every notch of it is sent.
    static func coastGoesOn(phase: NSEvent.Phase, momentumPhase: NSEvent.Phase,
                            modifiers: NSEvent.ModifierFlags,
                            scrolledWith: NSEvent.ModifierFlags?)
        -> (sends: Bool, scrolledWith: NSEvent.ModifierFlags?) {
        let held = modifiers.intersection(scrollModifierKeys)
        if !phase.isEmpty { return (true, held) }
        guard !momentumPhase.isEmpty else { return (true, scrolledWith) }
        let before = scrolledWith ?? held
        // Over, and the next coast may be one whose scroll is not seen.
        let over = momentumPhase.contains(.ended) || momentumPhase.contains(.cancelled)
        return (held == before, over ? nil : before)
    }

    // MARK: - Following the host's cursor

    /// When gaming mode holds the mouse, decided from facts alone.
    ///
    /// Kept apart from the side effects -- hiding the Mac's cursor, decoupling
    /// it from the mouse -- so the rule can be tested without a mouse. The rule
    /// is what went wrong: a game's pause menu showed its cursor, the Mac went
    /// on holding the mouse, and the menu had no pointer at all.
    ///
    /// Following the host means its cursor decides. Hidden -- GLFW's null
    /// cursor, ShowCursor(FALSE) -- is a game reading raw motion, so the mouse
    /// is taken as soon as the pointer is over the picture. Shown is a menu, so
    /// the mouse is given back, and a click in it is just a click.
    struct CapturePolicy: Equatable {
        /// What the host last said: its cursor is off the screen.
        private(set) var hostCursorHidden = false

        /// The host reports its cursor going away as well as its shape, so a
        /// shape from it can be trusted to mean "shown".
        ///
        /// An agent that does says so on every push, and the owner sets this
        /// from that. Otherwise it is learned from seeing the host both hide
        /// its cursor and show one -- both, not just "hidden": an agent older
        /// than the report only ever sends shapes, and one that misread a PC
        /// with no mouse could say "hidden" for ever. Following either would
        /// leave a click unable to take the mouse, or nothing able to give it
        /// back; until then a click takes it and ⌃⌥ releases it, as before.
        var hostReportsVisibility = false
        private var seenHidden = false
        private var seenShown = false

        /// ⌃⌥ let the mouse go while the game still had its cursor hidden.
        ///
        /// Held until the next click in the picture, or until the game shows a
        /// cursor and so ends the spell it was asking for: otherwise the very
        /// next move over the picture would take the mouse straight back.
        private(set) var releasedByHand = false

        enum Event: Equatable {
            /// The host pushed its cursor: hidden, or a shape.
            case hostCursor(hidden: Bool)
            /// A button went down.
            case click
            /// The pointer moved.
            case pointerMoved
            /// ⌃⌥ while the mouse was held.
            case releaseChord
            /// Nothing from the hand: focus or a setting changed.
            case reconsider
        }

        /// What the policy does not remember for itself.
        struct Moment {
            var mode: PointerMode
            var followsHostCursor: Bool
            /// The window is key and its input is being captured.
            var isActive: Bool
            /// The Mac's pointer is over the picture -- or, for anything but a
            /// click, a button is held.
            var pointerInside: Bool
            var isCaptured: Bool
        }

        /// Whether the host's cursor decides, rather than clicks and ⌃⌥ alone.
        func isFollowing(_ followsHostCursor: Bool) -> Bool {
            followsHostCursor && hostReportsVisibility
        }

        /// Take in `event`, and say whether the mouse should now be held.
        mutating func wantsCapture(after event: Event, _ now: Moment) -> Bool {
            switch event {
            case .hostCursor(let hidden):
                hostCursorHidden = hidden
                if hidden {
                    seenHidden = true
                } else {
                    seenShown = true
                    releasedByHand = false
                }
                if seenHidden && seenShown { hostReportsVisibility = true }
            case .click where now.pointerInside:
                releasedByHand = false
            case .releaseChord:
                releasedByHand = true
                return false
            default:
                break
            }
            return Self.shouldCapture(mode: now.mode,
                                      following: isFollowing(now.followsHostCursor),
                                      hostHidden: hostCursorHidden,
                                      isActive: now.isActive,
                                      pointerInside: now.pointerInside,
                                      releasedByHand: releasedByHand,
                                      isCaptured: now.isCaptured,
                                      clicked: event == .click)
        }

        /// The rule itself, with nothing remembered.
        static func shouldCapture(mode: PointerMode, following: Bool, hostHidden: Bool,
                                  isActive: Bool, pointerInside: Bool, releasedByHand: Bool,
                                  isCaptured: Bool, clicked: Bool) -> Bool {
            guard isActive, mode == .gaming else { return false }
            guard following else {
                // Clicks and ⌃⌥ alone: a click in the picture takes the mouse,
                // and only letting go gives it back.
                return isCaptured || (clicked && pointerInside)
            }
            // A cursor on the PC is a menu, and a menu needs a pointer.
            guard hostHidden else { return false }
            if isCaptured { return true }
            if clicked { return pointerInside }
            return pointerInside && !releasedByHand
        }
    }

    /// The host's cursor went off the screen, or came back as a shape.
    ///
    /// Called for every cursor push. In gaming mode, following the host, the
    /// game hiding its cursor takes the mouse if the pointer is over the
    /// picture, and the game showing one -- a pause menu, an inventory -- gives
    /// it back.
    ///
    /// Given back, the Mac's cursor reappears where it was taken, and the PC's
    /// is somewhere else: only motion was sent while the mouse was held, and
    /// Minecraft, for one, centres its cursor as a menu opens. The menu would
    /// then highlight the button under a pointer nobody can see until the
    /// first move. So the PC's cursor is put under the Mac's at once -- safe
    /// now, because a game that shows a cursor has stopped reading raw motion.
    public func hostCursorVisibilityChanged(hidden: Bool) {
        let wasHidden = policy.hostCursorHidden
        // Only gaming mode ever takes the mouse, so only it asks where the
        // pointer is.
        // Over the picture, held button or not: taken anywhere else -- a drag
        // carried past the window's edge or onto the title bar -- the hidden
        // cursor stays frozen there, and every click after goes to whatever
        // is under it: the title bar, another application.
        let inside = isCapturing && mode == .gaming && pointerCanBeTaken()
        apply(policy.wantsCapture(after: .hostCursor(hidden: hidden), moment(pointerInside: inside)),
              because: hidden ? "the PC hid its cursor" : "the PC showed its cursor")
        guard wasHidden, !hidden, isCapturing, !isPointerCaptured, mode == .gaming,
              policy.isFollowing(followsCursor),
              let pointer = pointerUnitPoint() else { return }
        sendUnitPosition(x: pointer.x, y: pointer.y)
    }

    /// The game has its cursor hidden and is reading raw motion, and the mouse
    /// is not captured: ⌃⌥ let it go, or the pointer is over something
    /// covering the picture. Only asked once a captured mouse has been ruled
    /// out.
    public var gameReadsMotion: Bool {
        policy.isFollowing(followsCursor) && policy.hostCursorHidden
    }

    /// The same of the window a dialog is shown over, for a dialog's capture:
    /// it is never told of the PC's cursor itself.
    public var ownerReadsMotion: () -> Bool = { false }

    /// Pointer events while `gameReadsMotion`, which mostly go nowhere.
    ///
    /// The host injects an absolute position as a jump of its cursor, which a
    /// game reading raw motion turns into a swing of its camera: the pointer
    /// travelling up to the title bar after ⌃⌥ would turn the player round,
    /// and the wheel on the way change what they hold. Neither is sent. A click
    /// in the picture has already taken the mouse back, in `takesPointer`; a
    /// release still goes, as the button alone, so nothing is left held down.
    private func handleUncapturedOverGame(_ event: NSEvent) {
        switch event.type {
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            releaseButton(event)
        default:
            if event.type == .mouseMoved { mouseMovedSeen += 1 }
            withheldFromGame += 1
        }
    }

    private func moment(pointerInside: Bool) -> CapturePolicy.Moment {
        CapturePolicy.Moment(mode: mode, followsHostCursor: followsCursor,
                             isActive: isCapturing, pointerInside: pointerInside,
                             isCaptured: isPointerCaptured)
    }

    private func apply(_ wanted: Bool, because reason: String) {
        if wanted {
            capturePointer(reason)
        } else {
            releasePointer(reason)
        }
    }

    /// Capture the mouse if this event is the one gaming mode takes it on.
    ///
    /// - Parameter deliversClick: false for a click that only brought the
    ///   window forward, which takes the mouse and is not itself sent.
    /// - Returns: true when the event has been handled as a captured one.
    private func takesPointer(on event: NSEvent, in view: NSView,
                              deliversClick: Bool = true) -> Bool {
        let isClick = Self.buttonDowns.contains(event.type)
        let isMove = event.type == .mouseMoved || Self.drags.contains(event.type)
        guard isClick || isMove else { return false }
        // In the picture itself, a click or a move alike: a drag that has
        // carried a held button out of it is taken when it comes back, not
        // where the frozen cursor would send every later click elsewhere.
        // Not over SolStream's own card, though it sits in the picture: a
        // card with a button -- Back to Apps -- had the mouse taken back the
        // moment it moved towards it.
        // Nor on the band the window is resized from; see `inResizeBand`.
        let inside = pictureUnitPoint(for: event, in: view) != nil
            && isOverOwnUI?(event.locationInWindow) != true
            && !isInResizeBand(event.locationInWindow, of: view)
        guard policy.wantsCapture(after: isClick ? .click : .pointerMoved,
                                  moment(pointerInside: inside)) else { return false }
        // The key window hears every move, wherever the pointer is -- over
        // another application's window covering the picture, too. A click is
        // delivered to the window it lands on, so only a move has to ask
        // whether the picture is really what is under the pointer. Asked only
        // now, when the answer would take the mouse.
        if isMove, !pointerIsOverPicture() { return false }

        if policy.isFollowing(followsCursor) {
            // The game has its cursor hidden and is reading motion, not
            // position: an absolute position now would turn its camera. So the
            // mouse is taken first, and this event goes as a captured one --
            // a click as the button alone.
            capturePointer(isClick ? "a click in the picture" : "the PC's cursor is hidden")
            if deliversClick { handleCapturedPointer(event, in: view) }
            return true
        }
        // The click that captures is also delivered: it is usually the one
        // that focuses the game, or fires. The position sent first puts the
        // host cursor where it was clicked, and motion is relative from there.
        sendPosition(for: event, in: view)
        capturePointer("a click in the picture")
        return !deliversClick
    }

    /// Where the Mac's pointer is in the picture right now, as 0...1 from its
    /// top-left -- or nil when it is not over the picture, or is under
    /// something drawn above it: the stats popover, another window. Always nil
    /// during a resize: decoupling the cursor would stop the frame under the
    /// hand dragging it.
    private func pointerUnitPoint() -> CGPoint? {
        if let pointerStandIn { return pointerStandIn() }
        guard let view = targetView, let window = view.window,
              !window.inLiveResize else { return nil }
        let onScreen = HandsAtMac.pointer
        guard NSWindow.windowNumber(at: onScreen, belowWindowWithWindowNumber: 0)
                == window.windowNumber else { return nil }
        let point = view.convert(window.convertPoint(fromScreen: onScreen), from: nil)
        let source = source(for: view)
        return Self.unitPoint(viewPoint: point, viewSize: view.bounds.size,
                              source: source, isFlipped: view.isFlipped,
                              unscaled: sizeDrawingUnscaled?(source.size))
    }

    private func pointerIsOverPicture() -> Bool {
        pointerUnitPoint() != nil
    }

    /// How far in from the left, right and bottom edges of a window that can
    /// be resized the mouse is not taken. AppKit's band is about 5 points at
    /// an edge and wider at the rounded corners.
    static let resizeBand: CGFloat = 16

    /// Whether a point in a window that can be resized, in the window's own
    /// coordinates, is where a left press may start a resize.
    ///
    /// Capturing freezes the Mac's cursor where it is. Frozen on that band --
    /// a pointer coming in from the side or up from the Dock is within a step
    /// of the edge at its first move over the picture -- every left click
    /// after began a resize of the window instead of reaching the game, and
    /// the camera stopped while the button was down. So the mouse is not
    /// taken there: the next move further in takes it. Not the top edge,
    /// which the title bar lies above.
    static func inResizeBand(windowPoint: CGPoint, windowSize: CGSize) -> Bool {
        windowPoint.x < resizeBand || windowPoint.x > windowSize.width - resizeBand
            || windowPoint.y < resizeBand
    }

    private func isInResizeBand(_ windowPoint: NSPoint, of view: NSView) -> Bool {
        guard let window = view.window, window.styleMask.contains(.resizable),
              !window.styleMask.contains(.fullScreen) else { return false }
        return Self.inResizeBand(windowPoint: windowPoint, windowSize: window.frame.size)
    }

    /// Whether the mouse may be taken where the pointer is now: over the
    /// picture, not over SolStream's own status/error card, and not on the
    /// band the window is resized from.
    private func pointerCanBeTaken() -> Bool {
        guard let unit = pointerUnitPoint() else { return false }
        guard let view = targetView else { return true }
        if pointerStandIn != nil {
            let viewPoint = NSPoint(x: unit.x * view.bounds.width,
                                    y: (view.isFlipped ? unit.y : 1 - unit.y) * view.bounds.height)
            let windowPoint = view.convert(viewPoint, to: nil)
            return isOverOwnUI?(windowPoint) != true
        }
        guard let window = view.window else { return true }
        let windowPoint = window.convertPoint(fromScreen: HandsAtMac.pointer)
        return isOverOwnUI?(windowPoint) != true && !isInResizeBand(windowPoint, of: view)
    }

    /// Where an event falls in the picture, or nil when it is outside it.
    private func pictureUnitPoint(for event: NSEvent, in view: NSView) -> CGPoint? {
        let source = source(for: view)
        return Self.unitPoint(viewPoint: view.convert(event.locationInWindow, from: nil),
                              viewSize: view.bounds.size, source: source,
                              isFlipped: view.isFlipped,
                              unscaled: sizeDrawingUnscaled?(source.size))
    }

    /// The view's size in pixels when a picture of a size is drawn in it pixel
    /// for pixel rather than scaled to fit. A pointer mapped as if it were
    /// scaled was up to a pixel and a half off, and its first pixels refused.
    public var sizeDrawingUnscaled: ((CGSize) -> CGSize?)?

    /// The part of the canvas a view shows: `sourceRect`, or else the whole
    /// canvas -- or the view's own size, before the canvas is known.
    private func source(for view: NSView) -> CGRect {
        sourceRect ?? CGRect(origin: .zero, size: canvasSize ?? view.bounds.size)
    }

    // MARK: - Captured pointer

    /// The stream has ended: the mouse is given back and not taken again --
    /// by a move over the picture, a click, or the host's cursor -- until
    /// input is live once more (`inputBecameLive`). Released alone, the next
    /// move over the error card took it straight back, the policy still
    /// seeing a hidden cursor and a pointer inside the picture.
    public func streamEnded() {
        pointerHeldBack = true
        releasePointer("the stream ended")
    }

    /// The stream `streamEnded` was said of shows pictures again, by itself:
    /// the same session, which the host lets go of nothing for, so nothing is
    /// pressed again as in `inputBecameLive`.
    public func streamResumed() {
        pointerHeldBack = false
    }

    /// See `streamEnded`.
    private var pointerHeldBack = false

    /// Give the mouse back as ⌃⌥ does: not taken again by a move over the
    /// picture, only by a click in it or by the game showing its cursor and
    /// hiding it again. Whether or not the mouse is held now -- a pointer
    /// still outside the picture must not be taken on its way in either.
    ///
    /// For a card that has grown a button while the game's cursor is still
    /// hidden. Released alone, the policy still saw a hidden cursor and a
    /// pointer in the picture, and the first move towards the button took
    /// the mouse straight back.
    public func releasePointerUntilClick(_ reason: String) {
        apply(policy.wantsCapture(after: .releaseChord, moment(pointerInside: true)),
              because: reason)
    }

    /// The window whose game has the mouse, if any has.
    private static weak var pointerHolder: InputCapture?

    private func capturePointer(_ reason: String) {
        guard !isPointerCaptured, !pointerHeldBack else { return }
        isPointerCaptured = true
        Self.pointerHolder = self
        relativeResidual = .zero
        sensitivity = CGFloat(Self.gamingSensitivity)
        lockSystemPointer(true)
        Log.info("[input] mouse captured for gaming (\(reason)); ⌃⌥ releases it")
        onPointerCaptureChanged?(true)
    }

    /// Give the mouse back to the Mac. Safe to call whether or not it is held.
    public func releasePointer(_ reason: String? = nil) {
        guard isPointerCaptured else { return }
        isPointerCaptured = false
        if Self.pointerHolder === self { Self.pointerHolder = nil }
        lockSystemPointer(false)
        Log.info("[input] mouse released" + (reason.map { " (\($0))" } ?? ""))
        onPointerCaptureChanged?(false)
    }

    /// Motion while captured, in canvas pixels, and what rounding left over.
    ///
    /// NSEvent's deltas are in points and already carry the Mac's pointer
    /// acceleration, which is what the hand on the mouse is calibrated to.
    /// Scaled by how many canvas pixels one point of this view shows, so a
    /// turn feels the same whatever size the window is, then by the chosen
    /// sensitivity.
    static func relativeMotion(deltaX: CGFloat, deltaY: CGFloat, pixelsPerPoint: CGFloat,
                               sensitivity: CGFloat, residual: CGPoint)
        -> (dx: Int, dy: Int, residual: CGPoint) {
        let scale = pixelsPerPoint * sensitivity
        let x = residual.x + deltaX * scale
        let y = residual.y + deltaY * scale
        let dx = Int(x.rounded(.towardZero))
        let dy = Int(y.rounded(.towardZero))
        return (dx, dy, CGPoint(x: x - CGFloat(dx), y: y - CGFloat(dy)))
    }

    private func handleCapturedPointer(_ event: NSEvent, in view: NSView) {
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            mouseMovedSeen += 1
            let perPoint = view.bounds.width > 0
                ? source(for: view).width * displayPixelsPerCanvasPixel / view.bounds.width : 1
            let motion = Self.relativeMotion(deltaX: event.deltaX, deltaY: event.deltaY,
                                             pixelsPerPoint: perPoint, sensitivity: sensitivity,
                                             residual: relativeResidual)
            relativeResidual = motion.residual
            if motion.dx != 0 || motion.dy != 0 {
                positionsSent += 1
                emit(SMTInput.mouseMoveRelative(deltaX: motion.dx, deltaY: motion.dy))
            }

        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            pressButton(event)

        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            // The mouse can be taken between a press and its release -- the
            // game hiding its cursor, or the window coming forward under a
            // click it never forwarded -- so this may have no press to match.
            releaseButton(event)

        case .scrollWheel:
            sendWheel(event)

        default:
            break
        }
    }

    /// A scroll event in Windows wheel units, carrying what rounding left over.
    ///
    /// Windows counts a wheel click as 120 units, and Chromium -- Edge, Chrome
    /// and every Electron app -- scrolls 100 device-independent pixels for it.
    /// The streamed window shows the capture display at one Mac point per
    /// host DIP (a 200% display in a Retina window), so 1.2 units a point
    /// moves the content exactly as far as the fingers moved on the trackpad,
    /// which is what macOS does. At 12 a point, as this was, content ran ten
    /// times further than the hand.
    ///
    /// A wheel mouse reports lines, one or more to a notch, and a notch is never
    /// less than a whole Windows one of 120: a game counts notches -- Minecraft changes hotbar slot
    /// once per 120, and less than that does nothing -- and every Windows app
    /// expects a wheel to arrive that way.
    ///
    /// The axes do not share a sign convention. AppKit's positive deltaY is
    /// up and its positive deltaX is LEFT (NSEvent.h: "-1 for swipe right and
    /// 1 for swipe left"); Windows' positive WHEEL is up and its positive
    /// HWHEEL is right. So vertical passes straight through and horizontal is
    /// negated — sending both unchanged scrolled sideways the wrong way.
    static let unitsPerPoint: CGFloat = 1.2
    static let unitsPerLine: CGFloat = 120

    static func wheelUnits(deltaX: CGFloat, deltaY: CGFloat, precise: Bool,
                           residual: CGPoint)
        -> (horizontal: Int, vertical: Int, residual: CGPoint) {
        // macOS slows a wheel turned slowly: the first notch, and each one
        // after a pause, is a tenth of a line, and ten of them went by before
        // the PC saw one.
        func lines(_ delta: CGFloat) -> CGFloat {
            precise || delta == 0 || abs(delta) >= 1 ? delta : (delta < 0 ? -1 : 1)
        }
        let deltaX = lines(deltaX), deltaY = lines(deltaY)
        let unit: CGFloat = precise ? unitsPerPoint : unitsPerLine
        // What is left over is carried only the way it was going. Carried
        // against a turn of the wheel, a leftover of 0.9 made the first notch
        // back 119, which Minecraft and anything else counting whole notches
        // ignores -- one lost step at every change of direction.
        func carried(_ left: CGFloat, toward delta: CGFloat) -> CGFloat {
            left != 0 && delta != 0 && (left > 0) != (delta > 0) ? 0 : left
        }
        let x = carried(residual.x, toward: -deltaX) - deltaX * unit
        let y = carried(residual.y, toward: deltaY) + deltaY * unit
        let horizontal = Int(x.rounded(.towardZero))
        let vertical = Int(y.rounded(.towardZero))
        return (horizontal, vertical,
                CGPoint(x: x - CGFloat(horizontal), y: y - CGFloat(vertical)))
    }

    /// Send the pointer position in the view's own coordinate space.
    ///
    /// View points are turned into a fraction of the canvas here, because that is
    /// all the wire carries: `sourceRect` says which part of the canvas this view
    /// is showing, and the host normalises the result across its own target. No
    /// reference rectangle travels with the packet — see `sourceRect`. macOS
    /// coordinates are bottom-left origin, Windows is top-left, hence the flip.
    /// - Parameter clampToEdge: pin an outside point to the edge of the picture
    ///   rather than refusing it. Used while a button is held: the host still has
    ///   that button down, and a selection or drag that stops tracking the moment
    ///   the pointer leaves the window is worse than one that tracks to the edge
    ///   and waits there.
    /// - Returns: whether a position actually went to the host. False means the
    ///   event was outside the picture, and a click there is not a click on the
    ///   remote application.
    @discardableResult
    private func sendPosition(for event: NSEvent, in view: NSView,
                              clampToEdge: Bool = false) -> Bool {
        let point = view.convert(event.locationInWindow, from: nil)
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return false }

        let source = self.source(for: view)
        let canvas = canvasSize ?? source.size
        guard canvas.width > 0, canvas.height > 0 else { return false }

        // Ignore events outside the video surface rather than clamping them to
        // the edge, which would drag the host pointer along the border — unless a
        // drag is in progress, where stopping is the worse of the two.
        let unscaled = sizeDrawingUnscaled?(source.size)
        let mapped = clampToEdge
            ? Self.clampedUnitPoint(viewPoint: point, viewSize: bounds.size, source: source,
                                    isFlipped: view.isFlipped, unscaled: unscaled)
            : Self.unitPoint(viewPoint: point, viewSize: bounds.size, source: source,
                             isFlipped: view.isFlipped, unscaled: unscaled)
        guard let unit = mapped else {
            positionsOutside += 1
            return false
        }
        sendCanvasPoint(unit: unit, source: source, canvas: canvas)
        return true
    }

    /// Send a unit point within the crop as an absolute position on the
    /// canvas, kept clear of its edges by `edgeGuard`.
    private func sendCanvasPoint(unit: CGPoint, source: CGRect, canvas: CGSize) {
        let target = Self.canvasPoint(unit: unit, source: source, edgeGuard: edgeGuard,
                                      guardsTop: guardsTopEdge)
        positionsSent += 1
        // Down, not to the nearest: a pixel covers [i, i+1), so a pointer at
        // 10.6 is over pixel 10, and sending 11 put it a pixel off.
        emit(SMTInput.mouseMoveAbsolute(x: Int(target.x.rounded(.down)),
                                            y: Int(target.y.rounded(.down)),
                                            referenceWidth: Int(canvas.width),
                                            referenceHeight: Int(canvas.height)))
    }

    /// Where a point in the view falls within the video, as 0...1 from its
    /// top-left. Nil when the point is outside the picture.
    ///
    /// The video layer scales with `.resizeAspect`, so whenever the crop's shape
    /// does not match the view's, the picture is letterboxed and sits inside a
    /// smaller box than the view. Measuring from the view's edges then introduces
    /// an error that GROWS with distance from the centre — the pointer drifts
    /// further the further it travels, which is exactly how this presents.
    ///
    /// The shapes normally match, because the host window is sized to follow this
    /// one. They stop matching for a few frames during a live resize, and
    /// whenever the host cannot give us the size we asked for.
    /// - Parameter unscaled: the view's size in pixels when the picture is
    ///   drawn in it pixel for pixel; see `sizeDrawingUnscaled`.
    static func unitPoint(viewPoint: CGPoint, viewSize: CGSize, source: CGRect,
                          isFlipped: Bool, unscaled: CGSize? = nil) -> CGPoint? {
        guard let unit = rawUnitPoint(viewPoint: viewPoint, viewSize: viewSize, source: source,
                                      isFlipped: isFlipped, unscaled: unscaled),
              (0...1).contains(unit.x), (0...1).contains(unit.y) else { return nil }
        return unit
    }

    /// The same mapping, but pinned to the edge instead of refused when the
    /// point falls outside the picture.
    static func clampedUnitPoint(viewPoint: CGPoint, viewSize: CGSize, source: CGRect,
                                 isFlipped: Bool, unscaled: CGSize? = nil) -> CGPoint? {
        guard let unit = rawUnitPoint(viewPoint: viewPoint, viewSize: viewSize, source: source,
                                      isFlipped: isFlipped, unscaled: unscaled) else { return nil }
        return CGPoint(x: min(max(unit.x, 0), 1), y: min(max(unit.y, 0), 1))
    }

    /// The mapping itself, neither refused nor pinned outside the picture;
    /// nil only when there is no picture to map into.
    private static func rawUnitPoint(viewPoint: CGPoint, viewSize: CGSize, source: CGRect,
                                     isFlipped: Bool, unscaled: CGSize?) -> CGPoint? {
        guard viewSize.width > 0, viewSize.height > 0,
              source.width > 0, source.height > 0 else { return nil }

        if let unscaled {
            // The picture's last pixels are repeated up to the view's edge: a
            // point there is over the last of them.
            func unit(_ at: CGFloat, _ view: CGFloat, _ pixels: CGFloat, _ picture: CGFloat) -> CGFloat {
                at > view ? at / view : min(at * pixels / view / picture, 1)
            }
            return CGPoint(x: unit(viewPoint.x, viewSize.width, unscaled.width, source.width),
                           y: unit(isFlipped ? viewPoint.y : viewSize.height - viewPoint.y,
                                   viewSize.height, unscaled.height, source.height))
        }

        let fit = min(viewSize.width / source.width, viewSize.height / source.height)
        let shown = CGSize(width: source.width * fit, height: source.height * fit)
        guard shown.width > 0, shown.height > 0 else { return nil }

        let inset = CGPoint(x: (viewSize.width - shown.width) / 2,
                            y: (viewSize.height - shown.height) / 2)
        // macOS is bottom-left origin, Windows is top-left, hence the flip.
        let fromTop = isFlipped ? viewPoint.y : viewSize.height - viewPoint.y
        return CGPoint(x: (viewPoint.x - inset.x) / shown.width,
                       y: (fromTop - inset.y) / shown.height)
    }

    /// Turn a unit position within the crop into a canvas coordinate, kept
    /// `edgeGuard` pixels clear of the crop's own edges.
    ///
    /// The outer band of a window is its resize grab area, so a pointer that can
    /// reach it can start a host-side resize — which belongs to the macOS window
    /// frame, not to the picture. Pinned rather than dropped, so the pointer
    /// still tracks to the edge of the usable area instead of freezing short of
    /// it.
    static func canvasPoint(unit: CGPoint, source: CGRect, edgeGuard: CGFloat,
                            guardsTop: Bool = true) -> CGPoint {
        // A crop narrower than two guards would invert the safe rectangle, so
        // the guard gives way rather than the geometry.
        let insetX = min(edgeGuard, max(0, (source.width - 1) / 2))
        let insetY = min(edgeGuard, max(0, (source.height - 1) / 2))
        var safe = source.insetBy(dx: insetX, dy: insetY)
        if !guardsTop {
            safe = CGRect(x: safe.minX, y: source.minY, width: safe.width,
                          height: safe.maxY - source.minY)
        }
        // The last pixel inside, not the edge past it: maxX is the first pixel
        // of whatever is to the right, and a drag held off the edge ended a
        // pixel into the neighbouring window.
        // With a guard the inset already keeps it inside.
        let lastX = insetX > 0 ? safe.maxX : max(safe.minX, safe.maxX - 1)
        let lastY = insetY > 0 ? safe.maxY : max(safe.minY, safe.maxY - 1)
        return CGPoint(x: min(max(source.minX + unit.x * source.width, safe.minX), lastX),
                       y: min(max(source.minY + unit.y * source.height, safe.minY), lastY))
    }

    /// The button a swipe between pages stands for: back for a positive
    /// deltaX and forward for a negative one, as the browsers on a Mac take
    /// it, so the PC goes the way the page would go here.
    ///
    /// Only the swipe macOS makes with three fingers, when it is set to; with
    /// two it is a scroll, and a page may want that itself.
    static func button(forSwipe deltaX: CGFloat) -> SMTInput.MouseButton? {
        deltaX == 0 ? nil : (deltaX > 0 ? .extra1 : .extra2)
    }

    private func button(for event: NSEvent) -> SMTInput.MouseButton? {
        Self.button(for: event.type, number: event.buttonNumber)
    }

    /// Which host button a Mac button event is.
    ///
    /// AppKit numbers the thumb buttons of a five-button mouse 3 (back) and 4
    /// (forward), and Windows calls them XBUTTON1 and XBUTTON2 -- which is what
    /// the wire's `extra1` and `extra2` become on the host. They used to be
    /// dropped here, so back and forward did nothing in a browser on the PC
    /// and a game bound to Mouse4 or Mouse5 never saw them. Anything beyond
    /// the fifth has no Windows button to be, and is still not sent.
    static func button(for type: NSEvent.EventType, number: Int) -> SMTInput.MouseButton? {
        switch type {
        case .leftMouseDown, .leftMouseUp: return .left
        case .rightMouseDown, .rightMouseUp: return .right
        case .otherMouseDown, .otherMouseUp:
            switch number {
            case 2: return .middle
            case 3: return .extra1
            case 4: return .extra2
            default: return nil
            }
        default: return nil
        }
    }
}
