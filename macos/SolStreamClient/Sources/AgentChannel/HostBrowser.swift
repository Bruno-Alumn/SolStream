import Foundation
import Darwin
import SolStreamLogging

/// A SolStream host found on the local network.
public struct DiscoveredHost: Sendable, Equatable, Identifiable, Hashable {
    /// The host's computer name, as it reports it.
    public let name: String
    /// The address it answered from. Always known: a host is discovered BY
    /// answering, so there is nothing left to resolve.
    public let address: String

    public var id: String { name }

    public var connectTarget: String { address }
}

/// Finds SolStream hosts, so nobody has to type an IP address.
///
/// One UDP datagram to the broadcast address, and a host that answers with
/// its name. No mDNS responder,
/// no service registration, and nothing to install on the Windows side beyond
/// the agent that is already running.
///
/// It reveals a computer name and the fact that SolStream is installed, to
/// anyone already on the same network segment — which a port scan establishes
/// anyway. It carries no token and grants nothing: a discovered host still
/// refuses every command until the Mac proves it holds the pairing token.
///
/// Discovery is a convenience and never a requirement. Broadcast does not cross
/// subnets and does not traverse a VPN like Tailscale, so typing an address
/// stays the way to reach anything that is not on this network.
public final class HostBrowser {

    private static let question = "SOLSTREAM-DISCOVER/1"
    private static let answerPrefix = "SOLSTREAM-HOST/1 "

    private var fd: Int32 = -1
    private var timer: DispatchSourceTimer?
    /// Each host by the address it answered from, and when it last answered,
    /// on the monotonic clock. Guarded by `lock`.
    private var found: [String: (host: DiscoveredHost, heard: UInt64)] = [:]
    private let lock = NSLock()
    /// Guarded by `lock`. Which run of discovery is current: a receive thread
    /// keeps going only while its own generation is, so a thread still inside
    /// `recvfrom` when the list is closed and reopened cannot carry on into the
    /// next run.
    private var running = false
    private var generation = 0
    /// Signalled by the current run's receive thread as it leaves.
    private var finished: DispatchSemaphore?

    /// How long a host may stay on the list without answering.
    ///
    /// Every host answers every ask, so silence means the PC has been shut
    /// down, has left the network, or has had SolStream stopped on it. Five
    /// missed answers rather than one, because a broadcast datagram is entitled
    /// to go missing and a machine flickering off the list and back on again is
    /// worse to pick from than one that lingers a few seconds.
    private static let hostTimeout: UInt64 = 10 * 1_000_000_000

    public var onChange: (([DiscoveredHost]) -> Void)?

    /// Whether the questions can go out, said on the main queue each time it
    /// changes: false when every one failed -- macOS keeping SolStream off the
    /// local network, or no network up yet -- and true again once one goes.
    /// Without it the list stayed empty and nothing said why.
    public var onCanAsk: ((Bool) -> Void)?
    /// Beside `onCanAsk(false)`, set before it is called: whether this Mac is
    /// on a network and was kept from asking it -- Local Network access off
    /// -- rather than on none. On the main queue.
    public private(set) var askingDenied = false

    enum AskState: Equatable {
        case canAsk
        case offline
        case denied
    }

    /// Guarded by `lock`.
    private var askState: AskState = .canAsk

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    public init() {}

    deinit { stop() }

    public func start() {
        lock.lock()
        guard !running else { lock.unlock(); return }
        lock.unlock()
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else {
            Log.error("[browse] no UDP socket: \(String(cString: strerror(errno)))")
            return
        }
        var yes: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        // Defensive: a send on this socket fails rather than raising SIGPIPE.
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        // The receive timeout is what gets the thread back out to look at
        // whether its run is still current; `stop()` closes the socket only
        // once it has left, and waits for that off the main thread.
        var timeout = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))

        let done = DispatchSemaphore(value: 0)
        lock.lock()
        guard !running else {
            lock.unlock()
            close(descriptor)
            return
        }
        generation += 1
        let run = generation
        running = true
        fd = descriptor
        finished = done
        askState = .canAsk
        lock.unlock()
        if Thread.isMainThread {
            askingDenied = false
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isCurrent(run) else { return }
                self.askingDenied = false
            }
        }

        // The descriptor and generation are handed over by value, so a thread
        // slow to retire never reads a socket belonging to a later run.
        let thread = Thread { [weak self] in
            defer { done.signal() }
            self?.receiveLoop(fd: descriptor, run: run)
        }
        thread.name = "solstream.discovery"
        thread.start()

        // Asked repeatedly rather than once: a PC that was asleep, or a Mac that
        // has just joined the network, has to be able to appear without the user
        // reopening the list.
        let source = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "solstream.discovery.ask"))
        source.schedule(deadline: .now(), repeating: .seconds(2))
        source.setEventHandler { [weak self] in self?.ask(run: run) }
        source.resume()
        timer = source
        Log.info("[browse] asking for SolStream hosts on the local network")
    }

    /// Stop discovery without blocking the caller, in an order that cannot
    /// hand a live descriptor to somebody else.
    ///
    /// The receive thread may be sitting in `recvfrom` on this descriptor, and
    /// a number closed under it goes straight back into the kernel's pool — the
    /// loser of that race reads somebody else's socket. `shutdown` cannot wake
    /// it (the socket is not connected; Darwin returns ENOTCONN), so the receive
    /// timeout does. The close therefore waits for the thread to leave, on a
    /// background queue: this is called from the main thread every time the
    /// host list closes. A thread that never leaves costs one leaked
    /// descriptor, which is the safe direction.
    public func stop() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false
        // Under the lock, which is what stands between this and an ask handler
        // that started before `cancel()` and is still inside `sendto`.
        let descriptor = fd
        fd = -1
        let done = finished
        finished = nil
        found.removeAll()
        lock.unlock()

        timer?.cancel()
        timer = nil

        DispatchQueue.global(qos: .utility).async {
            if done?.wait(timeout: .now() + 1.0) == .success {
                close(descriptor)
            } else {
                Log.error("[browse] the discovery thread did not stop; leaving its socket "
                          + "open rather than handing the number back")
            }
        }
    }

    private func isCurrent(_ run: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running && generation == run
    }

    private func ask(run: Int) {
        expire(run: run)
        // The send goes out under the lock, because `stop()` can be closing this
        // descriptor while this handler is standing here: cancelling a timer
        // does not wait for a handler that has already begun. Sending on a
        // number the kernel has just handed back out is the same hazard as
        // reading from one, and it would put a discovery datagram into whatever
        // socket got the number next.
        lock.lock()
        guard running, generation == run, fd >= 0 else { lock.unlock(); return }
        let payload = Data(Self.question.utf8)
        // Every network this Mac is on, not only the one 255.255.255.255
        // leaves by: a Mac on Ethernet and Wi-Fi at once, or with a VPN
        // holding the default route, otherwise asked one network or none.
        var sent = false
        var lastError: Int32 = 0
        let networks = Self.interfaceBroadcasts()
        for broadcast in [INADDR_BROADCAST] + networks {
            var target = sockaddr_in()
            target.sin_family = sa_family_t(AF_INET)
            target.sin_port = StreamPorts.discovery.bigEndian
            target.sin_addr.s_addr = broadcast
            let result = payload.withUnsafeBytes { raw in
                withUnsafePointer(to: &target) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                        sendto(fd, raw.baseAddress, raw.count, 0, address,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if result >= 0 { sent = true } else { lastError = errno }
        }
        let next = transitionAskState(sent: sent, hasNetworks: !networks.isEmpty)
        lock.unlock()
        if let next { deliverAskState(next, errno: lastError, run: run) }
    }

    /// Record one discovery ask result and notify on the main queue when the
    /// state changes; used by tests without opening a UDP socket.
    func recordAskResult(sent: Bool, hasNetworks: Bool, errno: Int32 = 0) {
        lock.lock()
        let run = running ? generation : nil
        let next = transitionAskState(sent: sent, hasNetworks: hasNetworks)
        lock.unlock()
        if let next { deliverAskState(next, errno: errno, run: run) }
    }

    /// Call with `lock` held.
    private func transitionAskState(sent: Bool, hasNetworks: Bool) -> AskState? {
        // On a network and still unable to send: macOS keeping SolStream off
        // it. On none: simply offline, which no setting fixes.
        let next: AskState = sent ? .canAsk : (hasNetworks ? .denied : .offline)
        guard next != askState else { return nil }
        askState = next
        return next
    }

    private func deliverAskState(_ next: AskState, errno: Int32, run: Int?) {
        switch next {
        case .canAsk:
            Log.info("[browse] asking the local network again")
        case .denied:
            Log.error("[browse] could not ask the local network for PCs (errno \(errno))")
        case .offline:
            Log.error("[browse] could not ask for PCs: no network up (errno \(errno))")
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let run, !self.isCurrent(run) { return }
            self.askingDenied = (next == .denied)
            self.onCanAsk?(next == .canAsk)
        }
    }

    /// The broadcast address of each IPv4 network this Mac is up on, loopback
    /// and point-to-point links left out. In network byte order, as
    /// `sin_addr` takes it.
    public static func interfaceBroadcasts() -> [in_addr_t] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let head = list else { return [] }
        defer { freeifaddrs(list) }
        var found: [in_addr_t] = []
        var entry: UnsafeMutablePointer<ifaddrs>? = head
        while let current = entry {
            entry = current.pointee.ifa_next
            let flags = Int32(current.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_BROADCAST != 0, flags & IFF_LOOPBACK == 0,
                  let address = current.pointee.ifa_dstaddr,
                  address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let broadcast = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr.s_addr
            }
            if broadcast != 0, broadcast != INADDR_BROADCAST, !found.contains(broadcast) {
                found.append(broadcast)
            }
        }
        return found
    }

    /// Drop hosts that have stopped answering.
    ///
    /// Without this the list only ever grew. A PC discovered once stayed on it
    /// for as long as the picker was open, however long ago it had been shut
    /// down, and choosing it spent the whole connect timeout reaching an address
    /// with nothing behind it — which reads as SolStream being broken rather
    /// than as the PC being off.
    private func expire(run: Int) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        guard running, generation == run else { lock.unlock(); return }
        // `&-` because these are unsigned and this is a difference: `now` is
        // never the earlier of the two, but a wrapping subtraction cannot trap
        // if that assumption is ever wrong, and the wrong answer it would give
        // is "expire this host", which the next ask undoes.
        let stale = found.filter { now &- $0.value.heard > Self.hostTimeout }.map(\.key)
        guard !stale.isEmpty else { lock.unlock(); return }
        for address in stale { found.removeValue(forKey: address) }
        let snapshot = sortedSnapshot()
        lock.unlock()
        Log.info("[browse] \(stale.count) host(s) stopped answering; dropping them")
        deliverChange(snapshot, run: run)
    }

    /// Deliver a host-list snapshot on the main queue only if `run` is still
    /// the active discovery generation.
    func deliverChange(_ snapshot: [DiscoveredHost], run: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(run) else { return }
            self.onChange?(snapshot)
        }
    }

    /// Advance the discovery run generation without opening a UDP socket; for tests.
    func beginRunForTesting() -> Int {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        running = true
        return generation
    }

    /// End a test-only discovery run without closing a socket.
    func endRunForTesting() {
        lock.lock()
        running = false
        found.removeAll()
        lock.unlock()
    }

    private func receiveLoop(fd: Int32, run: Int) {
        var buffer = [UInt8](repeating: 0, count: 512)
        while isCurrent(run) {
            var from = sockaddr_in()
            var fromLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    recvfrom(fd, &buffer, buffer.count, 0, address, &fromLength)
                }
            }
            guard n > 0 else { continue }
            // An answer comes from the port the question went to.
            guard from.sin_port == StreamPorts.discovery.bigEndian else { continue }
            guard let text = String(bytes: buffer[0..<n], encoding: .utf8),
                  text.hasPrefix(Self.answerPrefix) else { continue }

            guard let name = Self.cleanName(String(text.dropFirst(Self.answerPrefix.count)))
            else { continue }

            var addressText = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            var raw = from.sin_addr
            guard inet_ntop(AF_INET, &raw, &addressText, socklen_t(INET_ADDRSTRLEN)) != nil,
                  let address = String(validatingUTF8: addressText) else { continue }

            lock.lock()
            guard running, generation == run else { lock.unlock(); return }
            // Anything on the network can answer, so the list is bounded: past
            // this many PCs a flood of made-up answers would otherwise push
            // the row to type an address in off the screen.
            if found[address] == nil, found.count >= Self.maxFound {
                lock.unlock()
                continue
            }
            let host = DiscoveredHost(name: name, address: address)
            let changed = found[address]?.host != host
            found[address] = (host, DispatchTime.now().uptimeNanoseconds)
            let snapshot = sortedSnapshot()
            lock.unlock()
            if changed {
                deliverChange(snapshot, run: run)
            }
        }
    }

    /// More PCs than anyone has on one network.
    static let maxFound = 16

    /// A name an answer carries, fit to show: without control or formatting
    /// characters -- a right-to-left override would make one PC's row read as
    /// another's -- and short. Nil for one that is nothing once cleaned.
    static func cleanName(_ raw: String) -> String? {
        // 256 bytes holds 63 characters of any script. Characters alone are
        // no bound: one letter under any number of combining marks is one.
        cleanText(raw, characters: 63, bytes: 256)
    }

    /// Text from something that has proved nothing, fit to show as it is:
    /// on one line, without control or formatting characters, and no longer
    /// than `characters` and `bytes` of UTF-8 allow. Nil for text that is
    /// nothing once cleaned, or too long -- cut short, it would read as
    /// something its sender never said.
    static func cleanText(_ raw: String, characters: Int, bytes: Int) -> String? {
        // Before the scalars are walked: cleaning only ever shortens, and
        // what is refused here can be megabytes.
        guard raw.utf8.count <= bytes * 4 else { return nil }
        let kept = raw.unicodeScalars.filter {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator,
                 .privateUse, .surrogate, .unassigned:
                return false
            default:
                return true
            }
        }
        let text = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.utf8.count <= bytes, text.count <= characters else { return nil }
        return text
    }

    /// Every host found, by name. Call with `lock` held.
    private func sortedSnapshot() -> [DiscoveredHost] {
        found.values.map(\.host)
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Which remembered addresses are worth their own row, given what discovery
    /// has already found.
    ///
    /// The connect list draws from two places — hosts found on the network now,
    /// and addresses this Mac has connected to before — and they overlap. Seen
    /// for real: "DESKTOP-EXAMPLE(1)" from discovery listed directly above
    /// "DESKTOP-EXAMPLE.local" from recents, one PC twice, and picking the wrong
    /// one reaches a name that does not resolve. Matching the two address
    /// strings does not catch it, because neither string is the same.
    ///
    /// A machine is recognised by any of the names it can legitimately answer
    /// to: the address discovery would connect to, the address it resolved to,
    /// and its own hostname as a `.local` — including the hostname Bonjour had
    /// to rename, since "PC(1)" is still PC.
    public static func recentsWorthShowing(_ recents: [String],
                                           discovered: [DiscoveredHost]) -> [String] {
        // A name's case means nothing and a trailing dot is the same name,
        // as `TokenStore.sameHost` has it.
        func plain(_ host: String) -> String {
            host.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        }
        var known: Set<String> = []
        for host in discovered {
            known.insert(plain(host.address))
            // The bare name too: it is what a router's DNS or MagicDNS
            // answers to, and what a person types.
            known.insert(host.name.lowercased())
            known.insert("\(host.name).local".lowercased())

            if let base = baseName(of: host.name) {
                known.insert(base.lowercased())
                known.insert("\(base).local".lowercased())
            }
        }
        return recents.filter { !known.contains(plain($0)) }
    }

    /// "DESKTOP-PC(1)" -> "DESKTOP-PC", or nil when the name carries no
    /// Bonjour rename suffix.
    public static func baseName(of name: String) -> String? {
        guard name.hasSuffix(")"), let open = name.lastIndex(of: "(") else { return nil }
        let digits = name[name.index(after: open)..<name.index(before: name.endIndex)]
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber) else { return nil }
        let base = String(name[name.startIndex..<open])
        return base.isEmpty ? nil : base
    }
}
