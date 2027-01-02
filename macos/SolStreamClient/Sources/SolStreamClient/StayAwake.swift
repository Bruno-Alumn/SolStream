import Foundation
import SolStreamLogging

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
///
/// And for a picture somebody can see: with every stream window minimised,
/// covered or on another Space, the Mac is as idle as it would be without
/// them, and a stream left open behind everything kept the screen lit all
/// night just the same. The same `grace`, so stepping over to another Space
/// changes nothing.
final class StayAwake {
    /// How long a lost or hidden picture still holds: longer than a Wi-Fi blip, a PC's
    /// restart of the stream or a change of settings, so a film does not go
    /// dark over a short outage.
    static let grace: TimeInterval = 120

    private let begin: (String) -> NSObjectProtocol
    private let end: (NSObjectProtocol) -> Void
    /// Runs its block on the main thread after so many seconds, unless what
    /// it returns is called first.
    private let after: (TimeInterval, @escaping () -> Void) -> () -> Void
    private var activity: NSObjectProtocol?
    /// Calls off the release a lost or hidden picture is waiting for.
    private var cancelRelease: (() -> Void)?
    /// There is a picture, and a window it can be seen in. Both, or the hold
    /// goes after `grace`.
    private var hasPicture = false
    private var isSeen = true

    init(begin: @escaping (String) -> NSObjectProtocol = {
             beginActivity([.idleDisplaySleepDisabled, .userInitiated], $0)
         },
         end: @escaping (NSObjectProtocol) -> Void = endActivity,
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
    /// Told whenever `isHeld` changes.
    var onChange: ((Bool) -> Void)?

    /// A stream is opening, in a window that is about to be seen. Held once
    /// however often it is asked: Switch App and Retry start a stream over
    /// one already held.
    func hold() {
        hasPicture = true
        isSeen = true
        settle()
    }

    /// The stream is over.
    func release() {
        hasPicture = false
        letGo()
    }

    /// Hold, or start counting towards letting go. Counted from the first
    /// time either is missing: the watchdog says "stalled" every second or
    /// so, and a count started again by each would never end.
    private func settle() {
        if hasPicture, isSeen {
            cancelRelease?()
            cancelRelease = nil
            guard activity == nil else { return }
            activity = begin("Streaming from the PC")
            onChange?(true)
        } else if activity != nil, cancelRelease == nil {
            cancelRelease = after(Self.grace) { [weak self] in
                guard let self, self.cancelRelease != nil else { return }
                self.cancelRelease = nil
                self.letGo()
            }
        }
    }

    private func letGo() {
        cancelRelease?()
        cancelRelease = nil
        guard let activity else { return }
        end(activity)
        self.activity = nil
        onChange?(false)
    }

    /// The picture has stopped, or is being fetched again.
    func pictureLost() {
        hasPicture = false
        settle()
    }

    /// Pictures are coming: held, and held again if it had been let go --
    /// once a window can be seen.
    func pictureBack() {
        hasPicture = true
        settle()
    }

    /// Whether any stream window can be seen, whenever that may have changed.
    func seen(_ seen: Bool) {
        isSeen = seen
        settle()
    }

    deinit { release() }
}

/// What keeps the Mac awake, and nothing in a test run on somebody's.
private func beginActivity(_ options: ProcessInfo.ActivityOptions, _ reason: String) -> NSObjectProtocol {
    TestRun.mayUseTheMac ? ProcessInfo.processInfo.beginActivity(options: options, reason: reason)
                         : NSObject()
}

private func endActivity(_ activity: NSObjectProtocol) {
    if TestRun.mayUseTheMac { ProcessInfo.processInfo.endActivity(activity) }
}

/// Keeps the Mac from sleeping by itself while files are crossing, either
/// way. The display may sleep: nobody need watch.
///
/// Nothing did: a large file dropped on a window that was then minimised went
/// for as long as the display was lit or the sound output ran, which for a
/// stream nobody sees is a couple of minutes.
final class TransferHold {
    static let shared = TransferHold()

    private let begin: () -> NSObjectProtocol
    private let end: (NSObjectProtocol) -> Void
    private var crossing: Set<AnyHashable> = []
    private var activity: NSObjectProtocol?

    init(begin: @escaping () -> NSObjectProtocol = {
             beginActivity(.userInitiated, "Copying files to or from the PC")
         },
         end: @escaping (NSObjectProtocol) -> Void = endActivity) {
        self.begin = begin
        self.end = end
    }

    var isHeld: Bool { activity != nil }

    /// Main thread only. `who` is whatever sends or receives.
    func set(_ isCrossing: Bool, for who: AnyHashable) {
        if isCrossing { crossing.insert(who) } else { crossing.remove(who) }
        if !crossing.isEmpty, activity == nil {
            activity = begin()
        } else if crossing.isEmpty, let activity {
            end(activity)
            self.activity = nil
        }
    }
}
