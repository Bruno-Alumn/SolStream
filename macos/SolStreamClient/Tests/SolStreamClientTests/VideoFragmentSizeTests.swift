import XCTest
@testable import MediaSession

/// The host sizes its video fragments to the interface it reaches the Mac
/// through (windows/SolStreamAgent/media/video_payload.h), so a picture
/// arrives in pieces of 1432 bytes on Ethernet, 1212 over Tailscale, and no
/// fewer than 508. Reassembly goes by byte offset and must take all of them.
final class VideoFragmentSizeTests: XCTestCase {

    private func fragment(frameId: UInt32, offset: Int, payload: Data,
                          start: Bool, end: Bool) -> Data {
        var packet = Data(capacity: 16 + payload.count)
        packet.append(SMT.typeVideo)
        var flags: UInt8 = SMT.flagIdr
        if start { flags |= SMT.flagFrameStart }
        if end { flags |= SMT.flagFrameEnd }
        packet.append(flags)
        packet.append(0xF0)
        packet.append(0)
        packet.append(SMTPacket.be(UInt64(frameId), 4))
        packet.append(SMTPacket.be(UInt64(offset), 3))
        packet.append(0)
        packet.append(SMTPacket.be(1234, 4))
        packet.append(payload)
        return packet
    }

    func testAPictureReassemblesFromFragmentsOfAnyHostSize() {
        // 41.6 KB, a picture at the default rate; not a multiple of any size.
        let whole = Data((0..<41_603).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 / 251) })
        var frameId: UInt32 = 0
        for size in [1432, 1212, 508] {
            let reassembler = VideoReassembler()
            var pictures: [VideoReassembler.Picture] = []
            var damaged = 0
            reassembler.onPicture = { pictures.append($0) }
            reassembler.onDamaged = { _ in damaged += 1 }

            frameId += 1
            var offset = 0
            var fragments = 0
            while offset < whole.count {
                let chunk = min(size, whole.count - offset)
                let payload = whole.subdata(in: offset..<(offset + chunk))
                reassembler.ingest(fragment(frameId: frameId, offset: offset, payload: payload,
                                            start: offset == 0,
                                            end: offset + chunk == whole.count))
                offset += chunk
                fragments += 1
            }
            XCTAssertEqual(fragments, (whole.count + size - 1) / size, "\(size)")
            XCTAssertEqual(pictures.count, 1, "\(size)")
            XCTAssertEqual(pictures.first?.bytes, whole, "\(size)")
            XCTAssertEqual(pictures.first?.frameId, frameId, "\(size)")
            XCTAssertEqual(damaged, 0, "\(size)")
        }
    }
}
