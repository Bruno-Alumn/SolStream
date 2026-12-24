/// What the Mac's Edit menu does to a streamed application: the shortcut that
/// does the same on Windows.
public enum EditCommand: CaseIterable, Sendable {
    case undo, redo, cut, copy, paste, selectAll

    /// The letter pressed with Ctrl, as its Windows virtual key. By name and
    /// not by position: the menu says "Copy", and the key that types C is
    /// Copy whatever the PC's layout puts where a US keyboard has its C.
    public var windowsKey: UInt16 {
        switch self {
        case .undo, .redo: return 0x5A  // Z
        case .cut: return 0x58          // X
        case .copy: return 0x43         // C
        case .paste: return 0x56        // V
        case .selectAll: return 0x41    // A
        }
    }

    /// Redo is Ctrl+Shift+Z, as the ⇧⌘Z beside it in the menu reaches the PC,
    /// so that choosing the item and pressing its keys are the same thing
    /// there. Neither that nor Ctrl+Y is Redo in every Windows application.
    public var needsShift: Bool { self == .redo }
}
