import AppKit

/// Where the app list and the connect window were last put, for as long as
/// SolStream runs.
///
/// Both are built afresh each time they are needed -- after Back to Apps,
/// when the last stream window closes, after a reconnect -- and each new one
/// was centred: a list moved to the side, or to a second display, was back
/// in the middle after every stream. The top-left corner is what is kept,
/// not the frame: the connect window is as tall as its content, and the
/// corner is where the eye is.
enum WindowPlace {
    /// The app list and the Add App list can be up together, and are not
    /// one place.
    enum Slot: Hashable { case connect, appList, addApp }

    private static var corners: [Slot: NSPoint] = [:]

    /// Note where a window is. Only one on screen: a window laid out before
    /// it is shown has not been put anywhere by anyone.
    static func remember(_ window: NSWindow, as slot: Slot) {
        guard window.isVisible else { return }
        keep(NSPoint(x: window.frame.minX, y: window.frame.maxY), as: slot)
    }

    static func keep(_ corner: NSPoint, as slot: Slot) { corners[slot] = corner }

    /// Put a window where the last one in its slot was. False when there
    /// was none, or the place is no longer on a display: the caller centres.
    static func restore(_ window: NSWindow, as slot: Slot,
                        screens: [NSRect] = NSScreen.screens.map(\.visibleFrame)) -> Bool {
        guard let corner = corners[slot],
              reachable(corner, width: window.frame.width, on: screens) else { return false }
        window.setFrameTopLeftPoint(corner)
        return true
    }

    static func forget(_ slot: Slot) { corners[slot] = nil }

    /// Whether a window with its top-left at `corner` could be taken hold
    /// of: enough of its title bar on a display to drag it by. A display
    /// unplugged since must not leave the window where nobody can get at it.
    static func reachable(_ corner: NSPoint, width: CGFloat, on screens: [NSRect]) -> Bool {
        let bar = NSRect(x: corner.x, y: corner.y - titleBar, width: width, height: titleBar)
        return screens.contains { screen in
            let shown = screen.intersection(bar)
            return !shown.isNull && shown.width >= min(width, 120) && shown.height >= titleBar - 0.5
        }
    }

    private static let titleBar: CGFloat = 28
}
