import Foundation

/// Why the channel is not back yet, for the card that says "Reconnecting…".
///
/// The channel knows -- SolStream isn't running on the PC, nothing answers,
/// this Mac has no way there -- and the picker says it, but over a stream it
/// went nowhere: the card said "Waiting for the PC to answer" for as long as
/// the PC was asleep. Not from the first failure, which most drops have on
/// the way back: a few seconds of Wi-Fi are not a PC that needs looking at.
struct ReconnectTrouble {
    static let saidFrom = 4
    /// From which failure on the PC is looked for at other addresses.
    static let looksFrom = 3
    private var failures = 0
    /// Whether the PC has been gone long enough to be somewhere else.
    var shouldLook: Bool { failures >= Self.looksFrom }
    /// What to say, once there is something to.
    private(set) var message: String?

    /// - Returns: whether what to say has changed.
    mutating func failed(_ message: String) -> Bool {
        failures += 1
        guard failures >= Self.saidFrom, message != self.message else { return false }
        self.message = message
        return true
    }

    mutating func cameBack() { self = ReconnectTrouble() }
}

/// What the stream windows say when the picture is in trouble, decided in one
/// place from the trouble and from what the agent channel is doing.
///
/// Three reporters speak to the same windows -- the frame watchdog, the media
/// session's own end, and the agent channel's state -- and each used to decide
/// alone. So a final "Lost the connection" was painted over by the watchdog's
/// "Reconnecting…" a moment later, and "Stream failed" with its Try Again was
/// shown while the channel was coming back by itself, where pressing it threw
/// away windows that `onReconnected` was about to restore.
extension AppDelegate {
    /// The agent channel, as far as the windows' message goes.
    enum ChannelOutlook: Equatable {
        /// A socket is up.
        case up
        /// Down, and coming back by itself: `onReconnected` will restart the
        /// stream when it does.
        case returning
        /// Down for good -- refused, or closed on purpose. Nothing will bring
        /// the picture back without the person.
        case gone
    }

    static func outlook(isConnected: Bool, willReconnect: Bool) -> ChannelOutlook {
        // `willReconnect` first: it goes false a moment before the socket is
        // released, and a channel being torn down for good is not "up".
        guard willReconnect else { return .gone }
        return isConnected ? .up : .returning
    }

    enum StreamTrouble: Equatable {
        /// No frames for this long; a keyframe has been asked for.
        case stalled(seconds: Int)
        /// Asked repeatedly, and nothing came.
        case lost
        /// The media session ended: the host went quiet, or the socket would
        /// not open.
        case failed(String)
        /// A restart did not get the host streaming again. The message is the
        /// host's, when it gave one.
        case restartFailed(String?)
    }

    enum StreamNotice: Equatable {
        /// Open the stream again, over the channel that is up.
        case restart
        /// A spinner: something is already on its way to put it right.
        case status(title: String, detail: String)
        /// An error, with Try Again.
        case error(title: String, detail: String)
        /// Leave the windows as they are: the channel has already said
        /// something final, and its reason is the one worth reading.
        case keep
    }

    /// - Parameter canRestart: whether another restart may be tried now -- the
    ///   recovery's attempts are not used up.
    /// - Parameter finalErrorShown: whether the channel's own final failure is
    ///   already on the windows.
    /// - Parameter channelTrouble: why the channel has not come back yet, once it
    ///   has tried and failed; see `ReconnectTrouble`.
    static func notice(for trouble: StreamTrouble, channel: ChannelOutlook, host: String,
                       canRestart: Bool, finalErrorShown: Bool,
                       channelTrouble: String? = nil) -> StreamNotice {
        switch (channel, trouble) {
        case (.gone, _):
            if finalErrorShown { return .keep }
            return .error(title: "Lost the connection",
                          detail: "The connection to \(host) has ended. Try Again connects "
                              + "to it again.")
        case (.returning, _) where channelTrouble != nil:
            return .status(title: "Reconnecting…", detail: channelTrouble ?? "")
        case (_, .stalled(let seconds)):
            return .status(title: "Reconnecting…",
                           detail: "No picture for \(seconds)s — asking \(host) for a new frame")
        case (.returning, _):
            return .status(title: "Reconnecting…", detail: "Waiting for \(host) to answer")
        case (.up, .lost):
            return .restart
        case (.up, .failed(let message)):
            return canRestart ? .restart : .error(title: "Stream failed", detail: message)
        case (.up, .restartFailed(let message)):
            return canRestart
                ? .restart
                : .error(title: "Lost the stream",
                         detail: message.map { AppDelegate.startTroubleText($0, host: host) }
                             ?? "\(host) did not start streaming again. Choose Try Again.")
        }
    }
}
