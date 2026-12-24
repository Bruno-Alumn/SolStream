// SMTPacket.swift — SMT/1's packet layer on the Mac.
//
// The other half of windows/SolStreamAgent/media/smt.h, pinned by the same
// frozen vector in spike/smt-vectors: eight cleartext bytes, AES-256-GCM, the
// tag last, and the header as the AAD verbatim.
//
//   off  w  field
//    0   1  verEpoch   high nibble = version (1); low nibble = key epoch mod 16
//    1   1  sessTag    low byte of the derived 32-bit session id
//    2   6  counter    48-bit big-endian, per-direction AEAD invocation number
//    8   N  ciphertext
//  8+N  16  tag
//
// The packet TYPE is the first plaintext byte and therefore inside the AEAD. An
// observer cannot tell video from input from a keepalive, and a forger cannot
// turn one into another.

import Foundation
import CryptoKit

public enum SMT {
    public static let headerBytes = 8
    public static let tagBytes = 16
    public static let overhead = headerBytes + tagBytes
    /// 1500 MTU less IPv4+UDP (28) less the SMT overhead (24).
    public static let maxPlaintext = 1448

    public static let typePing: UInt8 = 0x01
    public static let typePong: UInt8 = 0x02
    public static let typeVideo: UInt8 = 0x10
    public static let typeAudio: UInt8 = 0x20
    public static let typeInput: UInt8 = 0x30
    public static let typeFeedback: UInt8 = 0x40
    public static let typeHostStat: UInt8 = 0x41
    public static let typeResend: UInt8 = 0x42
    public static let typeBye: UInt8 = 0x50

    public static let flagFrameStart: UInt8 = 0x01
    public static let flagFrameEnd: UInt8 = 0x04
    public static let flagIdr: UInt8 = 0x08
    /// Sent before, and asked for again.
    public static let flagResent: UInt8 = 0x10
}

/// One direction's sealing state.
///
/// The counter is never reset, including across a rekey: everything above it
/// indexes on it, and 2^48 invocations at 2500 packets a second is 3,570 years.
public final class SMTDirection {
    let key: SymmetricKey
    let fixed: Data
    private(set) var counter: UInt64 = 0

    public init(key: SymmetricKey, fixed: Data) {
        self.key = key
        self.fixed = fixed
    }

    func nextCounter() -> UInt64 {
        defer { counter &+= 1 }
        return counter
    }
}

/// A 1024-packet sliding replay window, recorded only AFTER the AEAD opens.
///
/// A counter that is merely old still has to fail authentication to prove it is
/// a replay rather than a reordering. Recording before the tag is checked would
/// let anyone puncture the window with garbage.
public struct SMTReplayWindow {
    private var highest: UInt64 = 0
    private var bits = [UInt64](repeating: 0, count: 16)
    private var started = false

    public init() {}

    public func seenOrTooOld(_ counter: UInt64) -> Bool {
        guard started else { return false }
        if counter > highest { return false }
        let behind = highest - counter
        if behind >= 1024 { return true }
        return (bits[Int(behind / 64)] >> (behind % 64)) & 1 == 1
    }

    public mutating func record(_ counter: UInt64) {
        if !started {
            started = true
            highest = counter
            bits[0] = 1
            return
        }
        if counter > highest {
            // Slot n is `highest - n`, so advancing `highest` moves every slot
            // up by `shift`: a 1024-bit left shift, done a word at a time. This
            // runs for nearly every packet, so it does not walk all 1024 bits.
            let shift = counter - highest
            if shift >= 1024 {
                for word in 0..<16 { bits[word] = 0 }
            } else {
                let words = Int(shift / 64)
                let carry = UInt64(shift % 64)
                for word in stride(from: 15, through: 0, by: -1) {
                    let from = word - words
                    var value: UInt64 = 0
                    if from >= 0 {
                        value = bits[from] << carry
                        if carry > 0 && from > 0 { value |= bits[from - 1] >> (64 - carry) }
                    }
                    bits[word] = value
                }
            }
            highest = counter
            bits[0] |= 1
            return
        }
        let behind = highest - counter
        if behind < 1024 { bits[Int(behind / 64)] |= 1 << (behind % 64) }
    }
}

public enum SMTPacket {

    static func be(_ value: UInt64, _ width: Int) -> Data {
        var out = Data(count: width)
        for i in 0..<width {
            out[i] = UInt8((value >> (8 * (width - 1 - i))) & 0xFF)
        }
        return out
    }

    static func readBE(_ bytes: ArraySlice<UInt8>) -> UInt64 {
        bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    /// Build one datagram.
    public static func seal(_ plaintext: Data, direction: SMTDirection,
                            sessionTag: UInt8) -> Data? {
        let counter = direction.nextCounter()
        let counterBytes = be(counter, 6)
        var header = Data(capacity: SMT.headerBytes)
        header.append((1 << 4) | 0)      // version 1, epoch 0
        header.append(sessionTag)
        header.append(counterBytes)

        var nonceBytes = Data(capacity: 12)
        nonceBytes.append(direction.fixed)
        nonceBytes.append(counterBytes)
        guard let nonce = try? AES.GCM.Nonce(data: nonceBytes),
              let box = try? AES.GCM.seal(plaintext, using: direction.key,
                                          nonce: nonce, authenticating: header)
        else { return nil }
        // One buffer, one copy of the ciphertext: `header + ciphertext + tag`
        // made two intermediate Datas, each a whole copy -- ~700 KB apiece for
        // a control-channel transfer chunk.
        var packet = Data(capacity: SMT.headerBytes + box.ciphertext.count + SMT.tagBytes)
        packet.append(header)
        packet.append(box.ciphertext)
        packet.append(box.tag)
        return packet
    }

    /// Verify and decrypt. Returns nil for anything that does not authenticate,
    /// which includes a forged header, because the header is the AAD.
    ///
    /// With `sessionTag`, a datagram carrying another is turned away with a
    /// byte compare before any GCM verify: a forged flood costs 1/256 of the
    /// work. Never an authority -- one that matches still has to authenticate.
    public static func open(_ datagram: Data, direction: SMTDirection,
                            window: inout SMTReplayWindow,
                            sessionTag: UInt8? = nil) -> (Data, UInt64)? {
        guard datagram.count >= SMT.overhead else { return nil }
        let (version, counter) = datagram.withUnsafeBytes { raw -> (UInt8, UInt64) in
            var counter: UInt64 = 0
            for i in 2..<SMT.headerBytes { counter = (counter << 8) | UInt64(raw[i]) }
            return (raw[0] >> 4, counter)
        }
        guard version == 1 else { return nil }
        if let sessionTag, datagram[datagram.startIndex + 1] != sessionTag { return nil }
        guard !window.seenOrTooOld(counter) else { return nil }

        let header = datagram.prefix(SMT.headerBytes)
        let body = datagram.dropFirst(SMT.headerBytes).dropLast(SMT.tagBytes)
        let tag = datagram.suffix(SMT.tagBytes)
        var nonceBytes = Data(capacity: 12)
        nonceBytes.append(direction.fixed)
        nonceBytes.append(datagram[(datagram.startIndex + 2)..<(datagram.startIndex + 8)])
        guard let nonce = try? AES.GCM.Nonce(data: nonceBytes),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: body, tag: tag),
              let plain = try? AES.GCM.open(box, using: direction.key,
                                            authenticating: header)
        else { return nil }
        window.record(counter)
        return (plain, counter)
    }
}
