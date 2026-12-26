// HostStat.swift — the host's own report, ten times a second.
//
// The other half of windows/SolStreamAgent/media/host_stat.h:
//
//   off  w  field
//    0   1  type = 0x41
//    1   1  conditions: bit 0, the PC has no sound output device;
//                       bit 1, it is encoding in software
//    2   2  how often this session has let go of all the Mac held
//    4   4  the highest input sequence applied with none missing, big-endian
//    8   8  the host's clock, microseconds since the session started
//
// A host that predates the conditions or the count sends zero there, which is
// no condition at all, and nothing let go of.

import Foundation

/// What the PC knows is wrong with the stream and this Mac cannot see.
public struct HostConditions: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// Sound was asked for and the PC has nothing to play it on, so there is
    /// none to capture.
    public static let noSoundDevice = HostConditions(rawValue: 0x01)
    /// The PC is encoding the picture on its processor.
    public static let softwareEncoder = HostConditions(rawValue: 0x02)

    static let known: HostConditions = [.noSoundDevice, .softwareEncoder]
}

struct SMTHostStat: Equatable {
    var inputAck: UInt32
    var conditions: HostConditions
    var lettingsGo: UInt16

    /// Parse a decrypted report, type byte included. Nil for one too short to
    /// hold the acknowledgement. A condition this build does not know is left
    /// out: a newer host's news is not this Mac's to guess at.
    init?(plaintext: Data) {
        guard plaintext.count >= 8 else { return nil }
        let b = [UInt8](plaintext.prefix(8))
        guard b[0] == SMT.typeHostStat else { return nil }
        inputAck = UInt32(SMTPacket.readBE(b[4..<8]))
        conditions = HostConditions(rawValue: b[1]).intersection(.known)
        lettingsGo = UInt16(SMTPacket.readBE(b[2..<4]))
    }

    /// Whether `count` is news after `last`. Not merely another: reports can
    /// arrive out of order, and an old one says an old count again.
    static func hasLetGo(_ count: UInt16, since last: UInt16) -> Bool {
        Int16(bitPattern: count &- last) > 0
    }
}
