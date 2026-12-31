import XCTest
import CryptoKit
import Darwin
@testable import MediaSession

/// A stand-in for the PC's end of a stream, on a real socket of this machine.
/// Sends what it is told, and keeps what the client says.
final class MediaLoopbackHost {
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
    /// Every input event heard, by its number, and how often each came.
    private(set) var input: [UInt32: Data] = [:]
    private(set) var timesHeard: [UInt32: Int] = [:]
    private(set) var byes = 0
    /// Input datagrams still to be lost on the way here.
    var losesInput = 0
    /// How long a ping's answer takes, or nil to leave pings unanswered. A
    /// round trip of nothing has the client give up on a lost part after
    /// 44 ms, and a busy machine can take that long to run a test.
    var pongAfter: TimeInterval?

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
            case SMT.typeFeedback: keyframesAsked += Int(plain[1] & 1)
            case SMT.typeResend: requests.append(plain)
            case SMT.typeBye: byes += 1
            case SMT.typePing:
                guard let pongAfter else { break }
                usleep(useconds_t(pongAfter * 1_000_000))
                send(Data([SMT.typePong]) + plain.dropFirst())
            case SMT.typeInput where losesInput > 0: losesInput -= 1
            case SMT.typeInput: hear([UInt8](plain))
            default: break
            }
        }
        return true
    }

    /// Events one behind the other: a number, a kind, a length and a body.
    private func hear(_ packet: [UInt8]) {
        var at = 4
        for _ in 0..<packet[1] {
            let number = UInt32(SMTPacket.readBE(packet[at..<at + 4]))
            let end = at + 6 + Int(packet[at + 5])
            input[number] = Data(packet[at + 4..<end])
            timesHeard[number, default: 0] += 1
            at = end
        }
    }

    /// What the host says ten times a second.
    func report(heard: UInt32 = 0, conditions: UInt8 = 0, lettingsGo: UInt8 = 0) {
        send(Data([SMT.typeHostStat, conditions, 0, lettingsGo])
             + SMTPacket.be(UInt64(heard), 4) + Data(count: 8))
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

    /// A real picture, in one datagram's worth of parts.
    func video(_ frameId: UInt32, _ coded: Data, idr: Bool) {
        let bytes = [UInt8](coded)
        for start in stride(from: 0, to: bytes.count, by: 1000) {
            let end = min(start + 1000, bytes.count)
            var flags: UInt8 = idr ? SMT.flagIdr : 0
            if start == 0 { flags |= SMT.flagFrameStart }
            if end == bytes.count { flags |= SMT.flagFrameEnd }
            send(Data([SMT.typeVideo, flags, 0xF0, 0]) + SMTPacket.be(UInt64(frameId), 4)
                 + SMTPacket.be(UInt64(start), 3) + Data(count: 5) + Data(bytes[start..<end]))
        }
    }

    /// Pictures of a stand-in: `parts` of a thousand bytes, each its own.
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
