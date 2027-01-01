import AgentChannel
import AppKit
import SolStreamLogging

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

/// Where the window of each streamed app was last put, and how big, kept
/// between runs.
///
/// An app moved to the second display and sized to fit there opened in the
/// middle of the main one, at the size it has on the PC, after every quit,
/// Switch App and Try Again. Only a place somebody chose is kept: a window
/// that was left as it opened opens the same way again.
enum StreamPlaces {
    struct Place: Codable, Equatable {
        /// The window's top-left corner on the Mac's displays.
        var corner: CGPoint
        /// The picture's size in points.
        var size: CGSize
    }

    private struct Entry: Codable {
        var key: String
        var place: Place
    }

    private static let defaultsKey = "SolStream.streamPlaces"
    /// The last this many apps, the oldest forgotten first.
    static let limit = 60

    /// The app on its PC: by its shortcut, or its name when it has none.
    static func key(for link: AppLink) -> String {
        prefix(link.host) + (link.path ?? link.name).lowercased()
    }

    /// The same app at the other addresses its PC is paired at: what was kept
    /// at home is there over Tailscale, and after the router gave the PC
    /// another address.
    static func otherKeys(for link: AppLink) -> [String] {
        TokenStore.addresses(pairedLike: link.host, named: nil)
            .filter { !AppLink.sameHost($0, link.host) }
            .map { host in
                var other = link
                other.host = host
                return key(for: other)
            }
    }

    private static func prefix(_ host: String) -> String { AppLink.hostKey(host) + "\n" }

    private static func entries(in defaults: UserDefaults) -> [Entry] {
        defaults.data(forKey: defaultsKey)
            .flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
    }

    private static func save(_ entries: [Entry], in defaults: UserDefaults) {
        guard !entries.isEmpty, let data = try? JSONEncoder().encode(entries) else {
            return defaults.removeObject(forKey: defaultsKey)
        }
        defaults.set(data, forKey: defaultsKey)
    }

    static func keep(_ place: Place, for key: String, in defaults: UserDefaults = .solStream) {
        let others = entries(in: defaults).filter { $0.key != key }
        save(others.suffix(limit - 1) + [Entry(key: key, place: place)], in: defaults)
    }

    /// - Parameter others: where to look when nothing is kept for `key`; the
    ///   latest of them.
    static func place(for key: String, or others: [String] = [],
                      in defaults: UserDefaults = .solStream) -> Place? {
        let entries = entries(in: defaults)
        return (entries.last { $0.key == key } ?? entries.last { others.contains($0.key) })?.place
    }

    /// Forget one PC's, or every one.
    static func forget(host: String? = nil, in defaults: UserDefaults = .solStream) {
        save(host.map { host in
            entries(in: defaults).filter { !$0.key.hasPrefix(prefix(host)) }
        } ?? [], in: defaults)
    }

    /// Which of `screens` a window kept at `place` opens on: the one with the
    /// most of it. Nil when it is on none, or could not be taken hold of there.
    static func screen(of place: Place, among screens: [NSRect]) -> Int? {
        guard WindowPlace.reachable(place.corner, width: place.size.width, on: screens) else { return nil }
        func shown(_ screen: NSRect) -> CGFloat {
            let part = screen.intersection(NSRect(x: place.corner.x,
                                                  y: place.corner.y - place.size.height,
                                                  width: place.size.width, height: place.size.height))
            return part.isNull ? 0 : part.width * part.height
        }
        return screens.indices.max { shown(screens[$0]) < shown(screens[$1]) }
    }

    /// Where to open a window kept at `place`, or nil when it could not be
    /// taken hold of there: that display is not connected, say.
    ///
    /// No bigger than the display it is on now, and stepped off the corner of
    /// any window already there, which it would hide or be hidden by.
    /// - Parameter chrome: what the window has beside its picture.
    static func opening(_ place: Place, chrome: CGSize, others: [CGPoint],
                        screens: [NSRect] = NSScreen.screens.map(\.visibleFrame)) -> Place? {
        guard place.size.width >= 1, place.size.height >= 1,
              WindowPlace.reachable(place.corner, width: place.size.width, on: screens) else {
            return nil
        }
        var opening = place
        if let screen = screen(of: place, among: screens).map({ screens[$0] }) {
            opening.size.width = min(place.size.width, screen.width - chrome.width)
            opening.size.height = min(place.size.height, screen.height - chrome.height)
        }
        let step: CGFloat = 22
        while others.contains(where: { abs($0.x - opening.corner.x) < step
                                       && abs($0.y - opening.corner.y) < step }) {
            opening.corner.x += step
            opening.corner.y -= step
        }
        return WindowPlace.reachable(opening.corner, width: opening.size.width, on: screens)
            ? opening : nil
    }
}
