// NetworkWatch.swift — what network this Mac has, and every change of it.
//
// Two watches. NWPathMonitor says whether there is a network, and tells of a
// change of the way out of this Mac. A VPN that carries only its own addresses,
// as Tailscale does, is not on that way, and nothing promises a word of it
// coming up. That an interface was given an address is what the system's
// configuration store says of any of them.

import Foundation
import Network
import SystemConfiguration

enum NetworkWatch {
    /// Tells, on `queue`, whether this Mac has a network: now, and at every
    /// change. Returns how to stop, to be called on `queue`.
    static func start(_ queue: DispatchQueue, tell: @escaping (Bool) -> Void) -> () -> Void {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { tell($0.status == .satisfied) }
        monitor.start(queue: queue)
        let stopAddresses = watchAddresses(queue) { tell(monitor.currentPath.status == .satisfied) }
        return {
            monitor.cancel()
            stopAddresses()
        }
    }

    private final class Listener {
        let changed: () -> Void
        init(_ changed: @escaping () -> Void) { self.changed = changed }
    }

    /// Calls `changed` on `queue` when an interface gains, loses or changes an
    /// IPv4 address. Not IPv6: Macs near each other come and go on those by
    /// themselves, and Tailscale always has one of each.
    static func watchAddresses(_ queue: DispatchQueue,
                               changed: @escaping () -> Void) -> () -> Void {
        // Held by the store, which has it let go of when it goes itself.
        let listener = Listener(changed)
        var context = SCDynamicStoreContext(
            version: 0, info: Unmanaged.passUnretained(listener).toOpaque(),
            retain: { UnsafeRawPointer(Unmanaged<Listener>.fromOpaque($0).retain().toOpaque()) },
            release: { Unmanaged<Listener>.fromOpaque($0).release() },
            copyDescription: nil)
        let store = withExtendedLifetime(listener) {
            SCDynamicStoreCreate(nil, "SolStream" as CFString, { _, _, info in
                info.map { Unmanaged<Listener>.fromOpaque($0).takeUnretainedValue().changed() }
            }, &context)
        }
        guard let store,
              SCDynamicStoreSetNotificationKeys(store, nil,
                                                ["State:/Network/Interface/[^/]+/IPv4"] as CFArray),
              SCDynamicStoreSetDispatchQueue(store, queue) else { return {} }
        return { SCDynamicStoreSetDispatchQueue(store, nil) }
    }
}
