import CoreGraphics
import AgentChannel

/// When the PC's virtual display is made larger under a stream.
///
/// It is given the size of this Mac's screen as an app is opened, and kept it:
/// opened on a MacBook and moved to the monitor beside it, an app could not be
/// made larger than the MacBook's screen, and in full screen was that picture
/// enlarged, until it was closed and opened again.
///
/// Only ever larger. Smaller saves nothing worth the moment without a picture
/// that a change costs, and going back and forth between two screens would
/// cost one each time.
enum CanvasGrowth {
    /// The size to ask for, or nil when the display is large enough for every
    /// screen its windows are on. Never less than it has on either side: other
    /// windows have their places there.
    /// - Parameter screens: what each of those screens wants; see
    ///   `AppDelegate.desiredCanvas`.
    static func size(for display: RemoteDisplay, screens: [CGSize]) -> CGSize? {
        guard display.isVirtual else { return nil }
        let now = CGSize(width: display.width, height: display.height)
        let wanted = screens.reduce(now) {
            CGSize(width: max($0.width, $1.width), height: max($0.height, $1.height))
        }
        return wanted == now ? nil : wanted
    }

    /// The smallest part of a window worth going on with.
    private static let leastShown = CGSize(width: 320, height: 200)

    /// The display the stream shows, when the PC's list has it at another size
    /// and every window is still on it. Nil otherwise, and for a real monitor,
    /// whose name Windows can give to another; see `AppDelegate.sameElsewhere`.
    static func resized(_ display: RemoteDisplay, in displays: [RemoteDisplay],
                        tiles: [CGRect]) -> RemoteDisplay? {
        guard display.isVirtual, let now = displays.first(where: {
            $0.name == display.name && $0.adapter == display.adapter
        }), now.width != display.width || now.height != display.height else { return nil }
        let whole = CGRect(x: 0, y: 0, width: now.width, height: now.height)
        let holds = tiles.allSatisfy { tile in
            let shown = whole.intersection(tile.offsetBy(dx: -CGFloat(display.x), dy: -CGFloat(display.y)))
            return shown.width >= min(tile.width, leastShown.width)
                && shown.height >= min(tile.height, leastShown.height)
        }
        return holds ? now : nil
    }
}
