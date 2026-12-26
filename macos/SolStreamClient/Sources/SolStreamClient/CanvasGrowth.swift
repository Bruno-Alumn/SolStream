import CoreGraphics
import AgentChannel

/// When the PC's virtual display is given another size under a stream.
///
/// It is given the size of this Mac's screen as an app is opened, and kept it:
/// opened on a MacBook and moved to the monitor beside it, an app could not be
/// made larger than the MacBook's screen, and in full screen was that picture
/// enlarged, until it was closed and opened again.
///
/// Each change costs a moment without a picture. So only for a screen that is
/// noticeably short of pixels, and never back to a size the display has had in
/// this stream: a window carried to and fro costs one, not one each time.
enum CanvasGrowth {
    /// The size to ask about, or nil when the display is large enough for
    /// every screen its windows are on.
    /// - Parameter screens: what each of those screens wants; see
    ///   `AppDelegate.desiredCanvas`.
    static func size(for display: RemoteDisplay, screens: [CGSize]) -> CGSize? {
        guard display.isVirtual, covered(screens, by: size(of: display)) < 1 else { return nil }
        return screens.reduce(.zero) {
            CGSize(width: max($0.width, $1.width), height: max($0.height, $1.height))
        }
    }

    static func size(of display: RemoteDisplay) -> CGSize {
        CGSize(width: display.width, height: display.height)
    }

    /// How much of the screen that is worst off `size` has the pixels for, 1
    /// being all of it.
    private static func covered(_ screens: [CGSize], by size: CGSize) -> CGFloat {
        screens.filter { $0.width > 0 && $0.height > 0 }
            .map { min(1, size.width / $0.width, size.height / $0.height) }.min() ?? 1
    }

    /// Whether `offered`, which is what the display would become, is worth
    /// the change, with all of `tiles` still on it.
    /// - Parameter had: the sizes it has had in this stream.
    static func isWorth(_ offered: CGSize, for display: RemoteDisplay, screens: [CGSize],
                        had: [CGSize], tiles: [CGRect]) -> Bool {
        !had.contains(offered)
            && covered(screens, by: offered) >= covered(screens, by: size(of: display)) * 1.05
            && resized(display, in: [display.resized(width: Int(offered.width), height: Int(offered.height))],
                       tiles: tiles) != nil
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
