import XCTest
import CryptoKit
import Darwin
@testable import MediaSession

/// The real client's receive loop, over a real socket on this machine, against
/// a stand-in for the host that loses a datagram and is asked for it.
final class MediaClientResendTests: XCTestCase {

    /// Sends what it is told, and keeps what the client says.
    private final class Host {
        let port: UInt16
        let keys = MediaKeys(hostToClient: SymmetricKey(size: .bits256),
                             clientToHost: SymmetricKey(size: .bits256),
                             fixedHostToClient: Data([1, 2, 3, 4, 5, 6]),
                             fixedClientToHost: Data([6, 5, 4, 3, 2, 1]),
                             sessionId: 77, hostAuth: Data(), clientAuth: Data())
        private let fd: Int32
        private let out: SMTDirection
        private let back: SMTDirection
        private var window = SMTReplayWindow()
        private var client = sockaddr_in()
        private(set) var requests: [Data] = []
        private(set) var keyframesAsked = 0

        init() throws {
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            self.fd = fd
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0
                }
            }
            try XCTSkipUnless(bound, "no socket on 127.0.0.1")
            port = UInt16(bigEndian: address.sin_port)
            var timeout = timeval(tv_sec: 0, tv_usec: 2000)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            out = SMTDirection(key: keys.hostToClient, fixed: keys.fixedHostToClient)
            back = SMTDirection(key: keys.clientToHost, fixed: keys.fixedClientToHost)
        }

        deinit { close(fd) }

        /// Take what the client sends until `done`, or for `seconds`.
        func listen(_ seconds: Double, until done: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(seconds)
            var buffer = [UInt8](repeating: 0, count: 2048)
            while !done() {
                guard Date() < end else { return false }
                var size = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = withUnsafeMutablePointer(to: &client) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        recvfrom(fd, &buffer, buffer.count, 0, $0, &size)
                    }
                }
                guard n > 0, let (plain, _) = SMTPacket.open(Data(buffer[0..<n]), direction: back,
                                                             window: &window, sessionTag: 77)
                else { continue }
                switch plain[0] {
                // Pings go unanswered. A round trip of nothing, which is what
                // there is here, would have the client give up after 44 ms, and
                // a busy machine can take that long to run this.
                case SMT.typeFeedback: keyframesAsked += Int(plain[1] & 1)
                case SMT.typeResend: requests.append(plain)
                default: break
                }
            }
            return true
        }

        /// `lost` ones take a packet counter and go nowhere.
        func send(_ plaintext: Data, lost: Bool = false) {
            guard let datagram = SMTPacket.seal(plaintext, direction: out, sessionTag: 77),
                  !lost else { return }
            datagram.withUnsafeBytes { raw in
                withUnsafePointer(to: &client) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        _ = sendto(fd, raw.baseAddress, raw.count, 0, $0,
                                   socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }

        func picture(_ frameId: UInt32, parts: Int, idr: Bool = false, losing: Int? = nil,
                     only: Int? = nil) {
            for part in 0..<parts where only == nil || part == only {
                var flags: UInt8 = only == nil ? 0 : SMT.flagResent
                if part == 0 { flags |= SMT.flagFrameStart }
                if part == parts - 1 { flags |= SMT.flagFrameEnd }
                if idr { flags |= SMT.flagIdr }
                var packet = Data([SMT.typeVideo, flags, 0xF0, 0])
                packet.append(SMTPacket.be(UInt64(frameId), 4))
                packet.append(SMTPacket.be(UInt64(part * 1000), 3))
                packet.append(Data(count: 5))
                packet.append(Data(repeating: UInt8(frameId * 10) + UInt8(part), count: 1000))
                send(packet, lost: part == losing)
            }
        }
    }

    private final class Seen {
        private let lock = NSLock()
        private var pictures: [[UInt8]] = []
        private var last = MediaClient.Stats()
        /// The first byte of each thousand, which says which part it was.
        func add(_ data: Data) {
            lock.lock()
            pictures.append(stride(from: 0, to: data.count, by: 1000).map { data[data.startIndex + $0] })
            lock.unlock()
        }
        func set(_ stats: MediaClient.Stats) { lock.lock(); last = stats; lock.unlock() }
        var all: [[UInt8]] { lock.lock(); defer { lock.unlock() }; return pictures }
        var stats: MediaClient.Stats { lock.lock(); defer { lock.unlock() }; return last }
    }

    private func open(_ host: Host, resendsVideo: Bool) -> (MediaClient, Seen) {
        let client = MediaClient(keys: host.keys, host: "127.0.0.1", port: host.port,
                                 resendsVideo: resendsVideo)
        let seen = Seen()
        client.onVideo = { data, _ in seen.add(data) }
        client.onStats = { seen.set($0) }
        XCTAssertTrue(client.start())
        return (client, seen)
    }

    /// Said ten times a second, and once a time it is news.
    func testThePCLettingGoIsToldOnce() throws {
        let host = try Host()
        let (client, _) = open(host, resendsVideo: false)
        defer { client.stop() }
        XCTAssertTrue(host.listen(5) { host.keyframesAsked == 1 })
        let told = Told()
        client.onHostLetGo = { told.add() }
        func report(_ count: UInt8) {
            host.send(Data([SMT.typeHostStat, 0, 0, count]) + Data(count: 12))
        }
        for count in [0, 1, 1, 0, 1] as [UInt8] { report(count) }
        XCTAssertFalse(host.listen(0.3) { told.count > 1 })
        XCTAssertEqual(told.count, 1)
        report(2)
        XCTAssertTrue(host.listen(5) { told.count == 2 })
    }

    private final class Told {
        private let lock = NSLock()
        private var times = 0
        func add() { lock.lock(); times += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return times }
    }

    func testTheClientAsksForWhatWasLostAndGoesOn() throws {
        let host = try Host()
        let (client, seen) = open(host, resendsVideo: true)
        defer { client.stop() }
        XCTAssertTrue(host.listen(5) { host.keyframesAsked == 1 })

        // Lost in the middle, with a picture after it.
        host.picture(1, parts: 2, idr: true)
        host.picture(2, parts: 5, losing: 1)
        host.picture(3, parts: 1)
        XCTAssertTrue(host.listen(5) { !host.requests.isEmpty })
        XCTAssertEqual(host.requests.first, VideoRepair.request(
            [VideoRange(frameId: 2, start: 1000, end: 2000)]))
        XCTAssertEqual(seen.all.count, 1, "the third waits for the second")
        host.picture(2, parts: 5, only: 1)
        XCTAssertTrue(host.listen(5) { seen.all.count == 3 })
        XCTAssertEqual(seen.all, [[10, 11], [20, 21, 22, 23, 24], [30]])

        // The last datagram, and nothing sent after it: only the clock can
        // tell. Well inside the 200 ms the socket waits for on its own.
        // The quickest of a few: a busy Mac may hold any one of them up.
        var quickest = TimeInterval.infinity
        var rounds = 0
        while rounds < 4, quickest >= 0.19 {
            let frame = UInt32(4 + rounds), first = UInt8(frame * 10)
            rounds += 1
            let already = host.requests.count
            let sent = Date()
            host.picture(frame, parts: 3, losing: 2)
            XCTAssertTrue(host.listen(5) { host.requests.count > already })
            quickest = min(quickest, Date().timeIntervalSince(sent))
            XCTAssertEqual(host.requests[already], VideoRepair.request(
                [VideoRange(frameId: frame, start: 2000, end: VideoRepair.toEnd)]))
            host.picture(frame, parts: 3, only: 2)
            XCTAssertTrue(host.listen(5) { seen.stats.framesRepaired == UInt64(1 + rounds) })
            XCTAssertEqual(seen.all.last, [first, first + 1, first + 2])
        }
        XCTAssertLessThan(quickest, 0.19)

        XCTAssertEqual(seen.stats.framesAsked, UInt64(1 + rounds))
        XCTAssertEqual(seen.stats.framesDamaged, 0)
        XCTAssertEqual(host.keyframesAsked, 1, "the opening one")
    }

    /// A host that did not say it sends again is never sent the request, and
    /// is asked for a keyframe at once, as every released Mac asks.
    func testAnOlderHostIsAskedForAKeyframeInstead() throws {
        let host = try Host()
        let (client, seen) = open(host, resendsVideo: false)
        defer { client.stop() }
        XCTAssertTrue(host.listen(5) { host.keyframesAsked == 1 })
        host.picture(1, parts: 2, idr: true)
        host.picture(2, parts: 5, losing: 1)
        host.picture(3, parts: 1)
        XCTAssertTrue(host.listen(5) { host.keyframesAsked == 2 })
        XCTAssertTrue(host.listen(5) { seen.stats.framesDamaged == 1 })
        XCTAssertEqual(host.requests, [])
        XCTAssertEqual(seen.all, [[10, 11]])
        XCTAssertEqual(seen.stats.framesAsked, 0)
    }
}
