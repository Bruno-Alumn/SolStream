import Foundation

/// Keeps the Mac's display on while a stream is open.
///
/// A film watched in a streamed browser is a stream nobody touches the Mac
/// through, and nothing said the Mac was busy: after the display-off idle time
/// the screen went dark, and if the Mac then slept, the stream dropped and came
/// back to a frozen frame until the watchdogs gave up on it. An activity with
/// idle display sleep disabled is what a video player holds, and it lets the
/// Mac sleep when the lid closes or the user asks.
///
/// Held for the picture, not for the window: a stream whose picture has been
/// gone for `grace` lets go, whatever its window says meanwhile. A PC that
/// shut down or slept with nobody at the Mac leaves "Reconnecting…" up for as
/// long as it stays off -- the channel tries for ever, by design -- and that
/// kept the display lit and the Mac awake all night. The picture coming back
/// holds again.
final class StayAwake {
    /// How long a lost picture still holds: longer than a Wi-Fi blip, a PC's
    /// restart of the stream or a change of settings, so a film does not go
    /// dark over a short outage.
    static let grace: TimeInterval = 120

    private let begin: (String) -> NSObjectProtocol
    private let end: (NSObjectProtocol) -> Void
    /// Runs its block on the main thread after so many seconds, unless what
    /// it returns is called first.
    private let after: (TimeInterval, @escaping () -> Void) -> () -> Void
    private var activity: NSObjectProtocol?
    /// Calls off the release a lost picture is waiting for.
    private var cancelRelease: (() -> Void)?

    init(begin: @escaping (String) -> NSObjectProtocol = {
             ProcessInfo.processInfo.beginActivity(
                 options: [.idleDisplaySleepDisabled, .userInitiated], reason: $0)
         },
         end: @escaping (NSObjectProtocol) -> Void = { ProcessInfo.processInfo.endActivity($0) },
         after: @escaping (TimeInterval, @escaping () -> Void) -> () -> Void = { delay, block in
             let item = DispatchWorkItem(block: block)
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
             return { item.cancel() }
         }) {
        self.begin = begin
        self.end = end
        self.after = after
    }

    var isHeld: Bool { activity != nil }

    /// Held once however often it is asked: Switch App and Retry start a
    /// stream over one already held.
    func hold() {
        guard activity == nil else { return }
        activity = begin("Streaming from the PC")
    }

    func release() {
        cancelRelease?()
        cancelRelease = nil
        guard let activity else { return }
        end(activity)
        self.activity = nil
    }

    /// The picture has stopped, or is being fetched again. Counted from the
    /// first report: the watchdog says "stalled" every second or so, and a
    /// count started again by each would never end.
    func pictureLost() {
        guard activity != nil, cancelRelease == nil else { return }
        cancelRelease = after(Self.grace) { [weak self] in
            guard let self, self.cancelRelease != nil else { return }
            self.cancelRelease = nil
            self.release()
        }
    }

    /// A picture is on screen: held, and held again if it had been let go.
    func pictureBack() {
        cancelRelease?()
        cancelRelease = nil
        hold()
    }

    deinit { release() }
}
