import Foundation

/// Asking the PC what an app list shows, once at a time.
///
/// The PC answers one request after another, and says whenever a window opens
/// or closes on it. Each of those used to be asked about at once: while the
/// Start Menu was still being read, every window that came or went added
/// another whole list to the queue, and the app somebody then chose waited
/// behind them all. What is asked for meanwhile is now asked once, when the
/// answer is in, so the newest answer is also the last to come.
///
/// On the main thread.
final class ListFill {
    /// To be called with the answer, before it is shown, and whether the apps
    /// came with it. Says whether the PC is being asked again already.
    typealias Answered = (_ gotApps: Bool) -> Bool

    private let ask: (_ apps: Bool, _ answered: @escaping Answered) -> Void
    private var isAsking = false
    /// Asked for since, and whether with the apps.
    private var again: Bool?

    init(ask: @escaping (_ apps: Bool, _ answered: @escaping Answered) -> Void) {
        self.ask = ask
    }

    /// The windows open on the PC, and its apps again too.
    func callAsFunction(apps: Bool) {
        guard !isAsking else {
            again = apps || again == true
            return
        }
        isAsking = true
        ask(apps) { [self] gotApps in
            isAsking = false
            guard let wanted = again else { return false }
            again = nil
            // Apps that have only just come are not read a second time.
            self(apps: wanted && !gotApps)
            return true
        }
    }
}
