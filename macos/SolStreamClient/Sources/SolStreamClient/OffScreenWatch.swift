import AgentChannel

/// Whether a streamed window has left the PC's screen, from the replies to the
/// status poll, and when that is worth saying.
///
/// Minimised or hidden there, it leaves its place on the capture display
/// empty, and the picture shows the desktop with nothing to say why.
struct OffScreenWatch {
    enum Reason: Equatable {
        case minimised
        /// Closed to the notification area, or put away by the application.
        case hidden

        var words: String {
            switch self {
            case .minimised: return "Minimised on the PC"
            case .hidden: return "Hidden on the PC"
            }
        }
    }

    /// What the window's subtitle should say; nil while it is on the screen.
    private(set) var said: Reason?
    /// What the last reply said, not yet believed the first time.
    private var last: Reason?

    /// Take one reply. Said only when two in a row agree: an application may
    /// hide its window for a moment while it makes it again, and one on its
    /// way out is hidden before it is gone. Taken back at the first that has
    /// the window on the screen.
    ///
    /// - Parameter placed: the PC has put the window where this Mac shows it.
    ///   Until then it may still be minimised from before, and the first
    ///   `place` is what brings it back.
    /// - Returns: whether to ask again soon rather than at the poll's own
    ///   pace, to be sure of it, and then to see the window come back.
    mutating func take(_ status: RemoteWindowStatus, placed: Bool) -> Bool {
        let now: Reason? = !placed ? nil
            : !status.isVisible ? .hidden
            : status.isMinimized ? .minimised : nil
        if now == nil || now == last { said = now }
        last = now
        return now != nil
    }
}
