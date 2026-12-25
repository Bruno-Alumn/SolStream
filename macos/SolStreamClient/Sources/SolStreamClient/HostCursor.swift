import AppKit
import Foundation

/// Which macOS cursor stands in for the Windows one.
///
/// The host captures without its pointer (IsCursorCaptureEnabled(false)) and
/// pushes the cursor's shape instead, so this Mac draws a real, local cursor
/// with no round trip behind it.
enum HostCursor {

    // MARK: - Visibility

    /// What the host sends when its cursor is off the screen: a game reading
    /// the mouse itself, which in gaming mode is the game asking for it. Not a
    /// shape, and a Mac that predates it draws its arrow, as it always did.
    static let hidden = "hidden"

    static func isHidden(_ shape: String) -> Bool { shape == hidden }

    // MARK: - Shape

    /// The macOS cursor closest to a Windows one.
    ///
    /// Approximate by necessity: the two sets do not correspond. Windows has
    /// diagonal resize cursors, which AppKit has only from macOS 15, and a
    /// four-way move cursor it has not at all, and macOS has no busy pointer an
    /// application is allowed to set — the spinner belongs to the system and
    /// means *this* app is not responding, which would be a lie. Those fall back
    /// to the arrow rather than to something that looks deliberate and is wrong.
    static func macCursor(for shape: String) -> NSCursor {
        switch shape {
        case "ibeam":      return .iBeam
        case "hand":       return .pointingHand
        case "crosshair":  return .crosshair
        case "resizeWE":   return .resizeLeftRight
        case "resizeNS":   return .resizeUpDown
        case "resizeNWSE": return diagonal(.topLeft)
        case "resizeNESW": return diagonal(.topRight)
        case "no":         return .operationNotAllowed
        case "uparrow":    return .resizeUp
        case "help":       return .contextualMenu
        // The PC drawing nothing is no reason for the Mac to: in desktop mode,
        // or with the mouse let go, the arrow is all there is to aim with.
        // While gaming mode holds the mouse the Mac's cursor is hidden anyway.
        case hidden:       return .arrow
        // "wait", "appstarting", "move" and anything an application drew
        // itself all land here.
        default:           return .arrow
        }
    }

    private enum Corner { case topLeft, topRight }

    private static func diagonal(_ corner: Corner) -> NSCursor {
        guard #available(macOS 15.0, *) else { return .arrow }
        return .frameResize(position: corner == .topLeft ? .topLeft : .topRight, directions: .all)
    }

}
