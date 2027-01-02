import Foundation
import Darwin
import AgentChannel
import SolStreamLogging

/// Waking a PC that is asleep, from the connect window.
///
/// A sleeping PC's network adapter keeps listening for one thing: a "magic
/// packet", six 0xFF bytes and then its own hardware address sixteen times,
/// sent to the whole network. So SolStream has to know the address before the
/// PC sleeps. It asks the host for it each time it connects (`wakeInfo`) and
/// keeps it per PC, with the broadcast address of the network the PC was on.
///
/// What it cannot do: wake a PC through Tailscale or from another network, as
/// a broadcast never leaves the network it is sent on, and wake a PC whose
/// adapter or BIOS has it turned off. The window says so when a wake is not
/// followed by an answer.
enum WakeOnLAN {
    /// One way to reach the PC's adapter: its hardware address, and the
    /// broadcast address of its network when the host knew it.
    struct Target: Codable, Equatable {
        var mac: String
        var broadcast: String?
    }

    /// The six bytes of "AA:BB:CC:DD:EE:FF" or "aa-bb-…", or nil.
    static func bytes(of mac: String) -> [UInt8]? {
        let parts = mac.split(whereSeparator: { $0 == ":" || $0 == "-" })
        guard parts.count == 6 else { return nil }
        let bytes = parts.compactMap { UInt8($0, radix: 16) }
        guard bytes.count == 6, bytes != [0, 0, 0, 0, 0, 0] else { return nil }
        return bytes
    }

    /// Six 0xFF, then the address sixteen times: 102 bytes.
    static func magicPacket(for mac: [UInt8]) -> Data {
        var packet = Data(repeating: 0xFF, count: 6)
        for _ in 0..<16 { packet.append(contentsOf: mac) }
        return packet
    }

    // MARK: - Kept per PC

    private static let key = "SolStream.wakeTargets"

    /// The targets kept for `host`, empty if it never said.
    static func targets(for host: String, in defaults: UserDefaults = .solStream) -> [Target] {
        guard let data = defaults.data(forKey: key),
              let all = try? JSONDecoder().decode([String: [Target]].self, from: data) else {
            return []
        }
        return all[host.lowercased()] ?? []
    }

    /// A dotted IPv4 address for `address`, thread-safely.
    private static func dotted(_ address: in_addr_t) -> String? {
        var raw = in_addr(s_addr: address)
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &raw, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(cString: buffer)
    }

    /// A PC-reported broadcast address only when it is a valid private or
    /// link-local IPv4 address (never public, loopback or multicast).
    static func lanBroadcast(_ text: String?) -> String? {
        guard let text else { return nil }
        var addr = in_addr()
        guard inet_pton(AF_INET, text, &addr) == 1 else { return nil }
        let ip = UInt32(bigEndian: addr.s_addr)
        let a = (ip >> 24) & 0xff
        let b = (ip >> 16) & 0xff
        let isPrivate = a == 10
            || (a == 172 && (16...31).contains(b))
            || (a == 192 && b == 168)
            || (a == 169 && b == 254)
        guard isPrivate else { return nil }
        return dotted(addr.s_addr)
    }

    static func setTargets(_ targets: [Target], for host: String,
                           in defaults: UserDefaults = .solStream) {
        var all = (defaults.data(forKey: key))
            .flatMap { try? JSONDecoder().decode([String: [Target]].self, from: $0) } ?? [:]
        let valid = targets.compactMap { target -> Target? in
            guard bytes(of: target.mac) != nil else { return nil }
            return Target(mac: target.mac, broadcast: lanBroadcast(target.broadcast))
        }
        if valid.isEmpty {
            all.removeValue(forKey: host.lowercased())
        } else {
            all[host.lowercased()] = valid
        }
        if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: key)
        }
    }

    /// What is known after a PC reports `new`: added to what it said
    /// before, not put in its place. A host lists only the adapters that are
    /// up, so a wired desktop that connected once over Wi-Fi with its cable
    /// out would otherwise lose the one address it can be woken through.
    /// The newer word on an address it repeats wins.
    ///
    /// At most `maxTargets`, newest first: Windows can give Wi-Fi a new random
    /// hardware address every day, and kept for ever, the list -- and the
    /// packets sent for every wake -- grew by one each day, all to addresses
    /// nothing answers to any more.
    static func merged(_ old: [Target], _ new: [Target]) -> [Target] {
        let reported = Set(new.map { $0.mac.uppercased() })
        return Array((new + old.filter { !reported.contains($0.mac.uppercased()) })
            .prefix(maxTargets))
    }

    static let maxTargets = 8

    static func forgetAll(in defaults: UserDefaults = .solStream) {
        defaults.removeObject(forKey: key)
    }

    /// Ask a connected host for its adapters, and add them to what is kept
    /// for `host`.
    static func learn(from agent: AgentConnection, host: String) {
        agent.wakeInfo { adapters in
            guard let adapters else { return }  // a host from before wakeInfo
            let reported = adapters.map { Target(mac: $0.mac, broadcast: $0.broadcast) }
            DispatchQueue.main.async {
                let targets = merged(Self.targets(for: host), reported)
                setTargets(targets, for: host)
                if !targets.isEmpty {
                    Log.info("[wake] \(host) can be woken: \(targets.count) adapter"
                             + (targets.count == 1 ? "" : "s"))
                }
            }
        }
    }

    // MARK: - Sending

    /// Whether a wake for `targets` can reach the PC from this Mac's networks,
    /// whose broadcast addresses are `broadcasts`: true when one of them is
    /// a network the PC was on, false when none is -- this Mac is away from
    /// it, and a broadcast never leaves its network -- and nil when the PC
    /// never said its network (an older host), and nothing can be said.
    static func reaches(_ targets: [Target], fromBroadcasts broadcasts: [in_addr_t]) -> Bool? {
        let theirs = targets.compactMap(\.broadcast).map { inet_addr($0) }
            .filter { $0 != INADDR_NONE }
        guard !theirs.isEmpty else { return nil }
        return theirs.contains { broadcasts.contains($0) }
    }

    /// Where a magic packet goes: the network 255.255.255.255 leaves by, the
    /// PC's own LAN broadcast as it last said it (restricted to `networks`
    /// when this Mac's interfaces are known), and every other network this Mac
    /// is on, whose broadcast addresses are `networks`. A Mac on Ethernet and
    /// Wi-Fi at once, or with a VPN holding the default route, otherwise missed
    /// a PC from before it said its network, or whose network was renumbered.
    static func destinations(for targets: [Target], networks: [in_addr_t] = []) -> [String] {
        var all = ["255.255.255.255"]
        let mine = networks.compactMap(dotted)
        let allowed = Set(mine)
        let reported = targets.compactMap { lanBroadcast($0.broadcast) }
            .filter { allowed.isEmpty || allowed.contains($0) }
        for broadcast in reported + mine where !all.contains(broadcast) {
            all.append(broadcast)
        }
        return all
    }

    /// Send the magic packet for every target, to every destination, on the
    /// two ports wake-on-LAN listens on. True if any packet left this Mac.
    @discardableResult
    static func wake(_ targets: [Target]) -> Bool {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var sent = false
        let networks = HostBrowser.interfaceBroadcasts()
        for target in targets {
            guard let mac = bytes(of: target.mac) else { continue }
            let packet = magicPacket(for: mac)
            for destination in destinations(for: [target], networks: networks) {
                for port: UInt16 in [9, 7] {
                    var address = sockaddr_in()
                    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                    address.sin_family = sa_family_t(AF_INET)
                    address.sin_port = port.bigEndian
                    guard inet_pton(AF_INET, destination, &address.sin_addr) == 1 else { continue }
                    let result = packet.withUnsafeBytes { bytes in
                        withUnsafePointer(to: &address) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                sendto(fd, bytes.baseAddress, bytes.count, 0, $0,
                                       socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                    if result == packet.count { sent = true }
                }
            }
        }
        Log.info("[wake] magic packet \(sent ? "sent" : "could not be sent") for "
                 + "\(targets.count) adapter\(targets.count == 1 ? "" : "s")")
        return sent
    }
}

/// A wake sent, and sent again for half a minute unless this is let go of.
///
/// Nobody answers a magic packet, and Wi-Fi neither acknowledges a broadcast
/// nor sends a lost one again: one packet lost was a minute of "Waking…" and
/// then a PC said not to have woken. Nor does an adapter listen while its PC
/// is still on its way to sleep. Main thread only.
final class WakeCall {
    /// Seconds after the first, at which it goes out again.
    static let again: [TimeInterval] = [1, 3, 8, 15, 30]

    /// Whether the first could be sent at all; when not, there are no more.
    let wasSent: Bool
    /// When the first went out.
    let sentAt: Date
    private var timers: [Timer] = []

    /// How late one may still go out. A Mac put to sleep in between sends
    /// what was due as it wakes, hours on, to a PC shut down since.
    static let latest: TimeInterval = 5

    /// - Parameter clock: the time of day, which goes on while the Mac sleeps.
    init(_ targets: [WakeOnLAN.Target], again: [TimeInterval] = WakeCall.again,
         clock: @escaping () -> Date = Date.init,
         send: @escaping ([WakeOnLAN.Target]) -> Bool = WakeOnLAN.wake) {
        let sent = clock()
        sentAt = sent
        wasSent = send(targets)
        guard wasSent else { return }
        timers = again.map { wait in
            let timer = Timer(timeInterval: wait, repeats: false) { _ in
                guard clock().timeIntervalSince(sent) < wait + Self.latest else { return }
                _ = send(targets)
            }
            // Common modes: a menu held open does not hold it up.
            RunLoop.main.add(timer, forMode: .common)
            return timer
        }
    }

    deinit { timers.forEach { $0.invalidate() } }
}
