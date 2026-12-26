import Foundation

/// Whether another picture can go to the display without waiting for it.
///
/// A Metal layer has three drawables. With all of them handed over, asking
/// for another holds the caller -- the main thread -- until the display has
/// shown one, and at a stream rate near the display's that was most pictures,
/// each also shown later than it had to be. The view asks here first, and
/// keeps the newest frame instead.
///
/// Every handed-over drawable is forgotten after `patience` at the latest. The
/// system says when it was shown, but need not for a window that went out of
/// sight or a display that went to sleep, and a picture must never wait for
/// good on a word that does not come. Asking too early only waits, as before.
struct DrawableGate {
    /// Handed over and not yet said to be shown, at most. All three: the word
    /// comes a refresh or so late, and with a limit of two a stream of 120 on
    /// a display of 120 lost a third of its pictures.
    static let limit = 3
    /// Several refreshes, of the slowest display too.
    static let patience: TimeInterval = 0.1

    private var waiting: [(id: Int, until: TimeInterval)] = []
    private var lastID = 0

    /// Whether another can be handed over at `now`.
    mutating func isOpen(at now: TimeInterval) -> Bool {
        waiting.removeAll { $0.until <= now }
        return waiting.count < Self.limit
    }

    /// One is handed over. The number to give `shown`.
    mutating func handOver(at now: TimeInterval) -> Int {
        lastID += 1
        waiting.append((lastID, now + Self.patience))
        return lastID
    }

    /// It reached the display, or never will.
    mutating func shown(_ id: Int) {
        waiting.removeAll { $0.id == id }
    }

    /// Draw the next one whatever is waiting.
    mutating func open() { waiting.removeAll() }

    /// When the longest waiting is given up on; nil with none.
    var opensAt: TimeInterval? { waiting.map(\.until).min() }
}
