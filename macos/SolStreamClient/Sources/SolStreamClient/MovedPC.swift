import AgentChannel
import Foundation

/// Finding a PC that has another address than the one a launcher, or the last
/// app, was kept with.
///
/// A router gives a PC a new address, and away from home it is reached by its
/// Tailscale one. The connect window has always coped with both; what goes
/// straight to an app did not, and "woke" a PC that was awake all along at an
/// address it no longer had. So while the kept address is tried, the PC is
/// also looked for: by its name among those answering on the network, and at
/// the other addresses this Mac is paired with it at. As in the connect
/// window, finding it only says where to knock. The PC there still has to
/// prove it holds the pairing token before anything is asked of it.
final class MovedPC {
    /// How long the kept address has to itself: one that is still right
    /// answers well within it, and is not left for another of the same PC's.
    static let headStart: TimeInterval = 1.5
    /// How long it is looked for in all.
    static let patience: TimeInterval = 4

    /// Starts looking on the network, telling the closure what it has found so
    /// far, and returns how to stop.
    typealias Discover = (@escaping ([DiscoveredHost]) -> Void) -> () -> Void

    /// Runs the closure on the main thread once that many seconds have passed.
    typealias After = (TimeInterval, @escaping () -> Void) -> Void

    /// What to do when it was not found, if the kept address has failed by then.
    var onNotFound: (() -> Void)?

    private var stopDiscovery: (() -> Void)?
    private var candidate: String?
    private var headStartOver = false
    private var onFound: ((String) -> Void)?

    var isRunning: Bool { onFound != nil }

    /// - Parameters:
    ///   - host: the address it was kept with.
    ///   - name: the PC's own name, as it gave it when paired; nil for none.
    ///   - others: the other addresses it is paired at.
    ///   - after: the clock; a test's own, so that it does not race the machine.
    ///   - isNamesake: whether an address is another PC by the same name.
    ///   - onFound: told the address it answers at, on the main thread, once
    ///     at most, and not after `stop`.
    init(host: String, name: String?, others: [String],
         headStart: TimeInterval = MovedPC.headStart, patience: TimeInterval = MovedPC.patience,
         after: After = { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) },
         discover: Discover = MovedPC.onTheNetwork,
         isNamesake: @escaping (String) -> Bool = { _ in false },
         reach: @escaping (String) -> Bool = {
             ConnectWindow.canReach(host: $0, port: StreamPorts.agent) == .open
         },
         onFound: @escaping (String) -> Void) {
        self.onFound = onFound
        if let name {
            stopDiscovery = discover { [weak self] hosts in
                if let address = Self.match(hosts, name: name, not: host,
                                            isNamesake: isNamesake) { self?.found(address) }
            }
        }
        for other in others where !AppLink.sameHost(other, host) {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard reach(other) else { return }
                DispatchQueue.main.async { self?.found(other) }
            }
        }
        after(headStart) { [weak self] in
            guard let self else { return }
            self.headStartOver = true
            self.tellIfFound()
        }
        after(patience) { [weak self] in
            guard let self, self.isRunning else { return }
            let notFound = self.onNotFound
            self.stop()
            notFound?()
        }
    }

    deinit { stopDiscovery?() }

    /// The kept address answered after all, or nobody is waiting any more.
    func stop() {
        onFound = nil
        onNotFound = nil
        stopDiscovery?()
        stopDiscovery = nil
    }

    private func found(_ address: String) {
        candidate = candidate ?? address
        tellIfFound()
    }

    private func tellIfFound() {
        guard headStartOver, let candidate, let tell = onFound else { return }
        stop()
        tell(candidate)
    }

    /// The address of the PC called `name` among `hosts`, when it is not
    /// `host`. Two PCs can share a name: one known to be the other is not it.
    static func match(_ hosts: [DiscoveredHost], name: String, not host: String,
                      isNamesake: (String) -> Bool = { _ in false }) -> String? {
        func plain(_ name: String) -> String { (HostBrowser.baseName(of: name) ?? name).lowercased() }
        let same = hosts.filter { plain($0.name) == plain(name) }
        // At the kept address as well: it is there, and only slow to answer.
        guard !same.contains(where: { AppLink.sameHost($0.connectTarget, host) }) else { return nil }
        return same.first { !isNamesake($0.connectTarget) }?.connectTarget
    }

    private static func onTheNetwork(_ tell: @escaping ([DiscoveredHost]) -> Void) -> () -> Void {
        let browser = HostBrowser()
        browser.onChange = tell
        browser.start()
        return { browser.stop() }
    }
}
