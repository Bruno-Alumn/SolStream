import Darwin
import XCTest
@testable import SolStreamClient

/// The magic packet that wakes a sleeping PC, and what is kept to send it.
final class WakeOnLANTests: XCTestCase {
    func testAHardwareAddressIsReadEitherWay() {
        XCTAssertEqual(WakeOnLAN.bytes(of: "0A:1B:C2:00:FF:09"), [0x0A, 0x1B, 0xC2, 0x00, 0xFF, 0x09])
        XCTAssertEqual(WakeOnLAN.bytes(of: "0a-1b-c2-00-ff-09"), [0x0A, 0x1B, 0xC2, 0x00, 0xFF, 0x09])
        XCTAssertNil(WakeOnLAN.bytes(of: "0A:1B:C2:00:FF"), "five bytes")
        XCTAssertNil(WakeOnLAN.bytes(of: "0A:1B:C2:00:FF:GG"))
        XCTAssertNil(WakeOnLAN.bytes(of: "00:00:00:00:00:00"), "no adapter has it")
    }

    func testTheMagicPacketIsSixFFsAndTheAddressSixteenTimes() {
        let mac: [UInt8] = [1, 2, 3, 4, 5, 6]
        let packet = WakeOnLAN.magicPacket(for: mac)
        XCTAssertEqual(packet.count, 102)
        XCTAssertEqual(Array(packet.prefix(6)), [UInt8](repeating: 0xFF, count: 6))
        for copy in 0..<16 {
            XCTAssertEqual(Array(packet[(6 + copy * 6)..<(12 + copy * 6)]), mac)
        }
    }

    func testItGoesEverywhereHereAndToThePCsOwnNetwork() {
        let targets = [WakeOnLAN.Target(mac: "0A:1B:C2:00:FF:09", broadcast: "192.168.1.255"),
                       WakeOnLAN.Target(mac: "0A:1B:C2:00:FF:0A", broadcast: "192.168.1.255"),
                       WakeOnLAN.Target(mac: "0A:1B:C2:00:FF:0B", broadcast: nil)]
        XCTAssertEqual(WakeOnLAN.destinations(for: targets), ["255.255.255.255", "192.168.1.255"])
        // And to every other network this Mac is on, each once.
        XCTAssertEqual(WakeOnLAN.destinations(for: targets, networks: [inet_addr("10.0.0.255"),
                                                                       inet_addr("192.168.1.255")]),
                       ["255.255.255.255", "192.168.1.255", "10.0.0.255"])
        XCTAssertEqual(WakeOnLAN.destinations(for: [targets[2]], networks: [inet_addr("10.0.0.255")]),
                       ["255.255.255.255", "10.0.0.255"], "a PC that never said its network")
    }

    /// One packet lost on Wi-Fi is no PC left asleep: it goes out again, until
    /// the PC has answered.
    func testAWakeIsSentAgainUntilItIsLetGoOf() {
        let targets = [WakeOnLAN.Target(mac: "0A:1B:C2:00:FF:09", broadcast: nil)]
        var sent = 0
        func pass(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        var call: WakeCall? = WakeCall(targets, again: [0.05, 0.1]) { sent += $0.count; return true }
        XCTAssertEqual(sent, 1, "the first at once")
        XCTAssertEqual(call?.wasSent, true)
        // However late: what an earlier test left on the main thread can hold
        // the timers up. Then a while more, for any it should not send.
        let end = Date().addingTimeInterval(10)
        while sent < 3, Date() < end { pass(0.02) }
        pass(0.2)
        XCTAssertEqual(sent, 3)
        call = WakeCall(targets, again: [0.2]) { sent += $0.count; return true }
        call = nil
        pass(0.5)
        XCTAssertEqual(sent, 4, "went on after it was let go of")
        // Nothing could be sent: said, and not tried behind anyone's back.
        call = WakeCall(targets, again: [0.05]) { sent += $0.count; return false }
        XCTAssertEqual(call?.wasSent, false)
        pass(0.3)
        XCTAssertEqual(sent, 5)
        // Due while the Mac slept, hours ago: not sent as it wakes.
        var now = Date()
        call = WakeCall(targets, again: [0.05, 0.1], clock: { now }) { sent += $0.count; return true }
        XCTAssertEqual(sent, 6)
        now += 3600
        pass(0.4)
        XCTAssertEqual(sent, 6, "woke a PC an hour later")
        // No later than the minute a PC is given to wake.
        XCTAssertLessThan(WakeCall.again.max() ?? .infinity, LaunchWake.wait)
    }

    func testWhatAPCSaidIsKeptForItAlone() throws {
        let suite = FileManager.default.temporaryDirectory
            .appendingPathComponent("wake-\(UUID().uuidString)").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        XCTAssertEqual(WakeOnLAN.targets(for: "gaming-pc", in: defaults), [])
        let target = WakeOnLAN.Target(mac: "0A:1B:C2:00:FF:09", broadcast: "192.168.1.255")
        WakeOnLAN.setTargets([target, WakeOnLAN.Target(mac: "bad", broadcast: nil)],
                             for: "Gaming-PC", in: defaults)
        XCTAssertEqual(WakeOnLAN.targets(for: "gaming-pc", in: defaults), [target],
                       "by name whatever its case, and without what is not an address")
        XCTAssertEqual(WakeOnLAN.targets(for: "office-pc", in: defaults), [])

        // A PC that now reports none is forgotten.
        WakeOnLAN.setTargets([], for: "gaming-pc", in: defaults)
        XCTAssertEqual(WakeOnLAN.targets(for: "gaming-pc", in: defaults), [])
    }

    /// A PC that reports only the adapter it is up on now keeps the one it
    /// reported before: a desktop connected once over Wi-Fi is still woken
    /// over its cable.
    func testWhatAPCSaysIsAddedToWhatItSaidBefore() {
        let wired = WakeOnLAN.Target(mac: "0A:1B:C2:00:FF:09", broadcast: "192.168.1.255")
        let wifi = WakeOnLAN.Target(mac: "0A:1B:C2:00:FF:0A", broadcast: "192.168.1.255")
        let movedWired = WakeOnLAN.Target(mac: "0a:1b:c2:00:ff:09", broadcast: "10.0.0.255")
        XCTAssertEqual(WakeOnLAN.merged([wired], [wifi]), [wifi, wired])
        XCTAssertEqual(WakeOnLAN.merged([wired, wifi], [movedWired]), [movedWired, wifi],
                       "the newer word on the same adapter wins")
        XCTAssertEqual(WakeOnLAN.merged([wired], []), [wired], "nothing up now forgets nothing")
    }

    /// A new random Wi-Fi address every day does not grow the list for ever.
    func testOnlyTheNewestAddressesAreKept() {
        var kept: [WakeOnLAN.Target] = []
        for day in 0..<30 {
            let mac = String(format: "02:00:00:00:00:%02X", day)
            kept = WakeOnLAN.merged(kept, [WakeOnLAN.Target(mac: mac, broadcast: nil)])
        }
        XCTAssertEqual(kept.count, WakeOnLAN.maxTargets)
        XCTAssertEqual(kept.first?.mac, "02:00:00:00:00:1D", "the newest first")
    }

    /// A wake reaches the PC only from a network it was on; from another the
    /// window says so at once. Nothing is said for a PC that never told.
    func testAWakeKnowsWhenThisMacIsAwayFromThePCsNetwork() {
        let home = [WakeOnLAN.Target(mac: "AA:BB:CC:DD:EE:FF", broadcast: "192.168.1.255")]
        XCTAssertEqual(WakeOnLAN.reaches(home, fromBroadcasts: [inet_addr("192.168.1.255")]), true)
        XCTAssertEqual(WakeOnLAN.reaches(home, fromBroadcasts: [inet_addr("10.0.0.255")]), false)
        XCTAssertEqual(WakeOnLAN.reaches(home, fromBroadcasts: []), false, "offline")
        let older = [WakeOnLAN.Target(mac: "AA:BB:CC:DD:EE:FF", broadcast: nil)]
        XCTAssertNil(WakeOnLAN.reaches(older, fromBroadcasts: [inet_addr("10.0.0.255")]))
        // Either of its networks will do.
        let both = home + [WakeOnLAN.Target(mac: "11:22:33:44:55:66", broadcast: "10.0.0.255")]
        XCTAssertEqual(WakeOnLAN.reaches(both, fromBroadcasts: [inet_addr("10.0.0.255")]), true)
    }

    /// Only valid private or link-local IPv4 broadcasts from the PC are kept or
    /// sent to; public, loopback, multicast, malformed and off-subnet targets
    /// are dropped.
    func testNonLANBroadcastsFromThePCAreDropped() throws {
        let suite = FileManager.default.temporaryDirectory
            .appendingPathComponent("wake-lan-\(UUID().uuidString)").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        let suspicious = [
            WakeOnLAN.Target(mac: "0A:1B:C2:00:FF:01", broadcast: "8.8.8.8"),
            WakeOnLAN.Target(mac: "0A:1B:C2:00:FF:02", broadcast: "203.0.113.255"),
            WakeOnLAN.Target(mac: "0A:1B:C2:00:FF:03", broadcast: "127.0.0.1"),
            WakeOnLAN.Target(mac: "0A:1B:C2:00:FF:04", broadcast: "224.0.0.1"),
            WakeOnLAN.Target(mac: "0A:1B:C2:00:FF:05", broadcast: "not-an-ip"),
            WakeOnLAN.Target(mac: "0A:1B:C2:00:FF:06", broadcast: "172.16.0.255"),
            WakeOnLAN.Target(mac: "0A:1B:C2:00:FF:07", broadcast: "169.254.255.255"),
        ]
        WakeOnLAN.setTargets(suspicious, for: "pc", in: defaults)
        let stored = WakeOnLAN.targets(for: "pc", in: defaults)
        XCTAssertEqual(stored.map(\.broadcast), [nil, nil, nil, nil, nil, "172.16.0.255", "169.254.255.255"])

        XCTAssertEqual(WakeOnLAN.destinations(for: suspicious),
                       ["255.255.255.255", "172.16.0.255", "169.254.255.255"])
        // When this Mac's own interface broadcasts are known, a PC-reported
        // address not matching any of them is not probed.
        XCTAssertEqual(
            WakeOnLAN.destinations(for: suspicious, networks: [inet_addr("10.0.0.255")]),
            ["255.255.255.255", "10.0.0.255"])
    }
}
