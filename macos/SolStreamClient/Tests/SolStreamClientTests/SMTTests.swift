import XCTest
import CryptoKit
@testable import MediaSession

/// SMT/1, checked where it is cheapest to check: before a socket is involved.
///
/// The first test is the important one. It reproduces the frozen vector from
/// `spike/smt-vectors` — the same fixed scalars, nonces, host count and token —
/// and asserts the exact datagram both languages must produce. If the Mac's key
/// schedule and the Windows agent's ever drift apart, every packet fails its
/// authentication tag and there is nothing in any log to say why; this fails
/// first, in `swift test`, with a hex string to compare.
final class SMTVectorTests: XCTestCase {

    /// The scalars are 0x11… and 0x22… repeated rather than random, because a
    /// vector nobody can retype by hand is a vector nobody checks.
    private func fixedKeys() throws -> MediaKeys {
        let clientPriv = try P256.KeyAgreement.PrivateKey(
            rawRepresentation: Data(repeating: 0x11, count: 32))
        let hostPriv = try P256.KeyAgreement.PrivateKey(
            rawRepresentation: Data(repeating: 0x22, count: 32))
        let secret = try clientPriv.sharedSecretFromKeyAgreement(with: hostPriv.publicKey)

        let keys = MediaKeySchedule.derive(
            clientPublic: clientPriv.publicKey.x963Representation,
            hostPublic: hostPriv.publicKey.x963Representation,
            clientNonce: Data(repeating: 0xAA, count: 32),
            hostNonce: Data(repeating: 0xBB, count: 32),
            hostCount: 42,
            secret: secret.withUnsafeBytes { Data($0) },
            token: "00112233445566778899aabbccddeeff")
        return try XCTUnwrap(keys)
    }

    func testTheFrozenDatagramIsStillProduced() throws {
        let keys = try fixedKeys()
        let direction = SMTDirection(key: keys.hostToClient, fixed: keys.fixedHostToClient)
        let plaintext = Data([0x01]) + Data("SMT/1 ping".utf8)

        // Counter 0 first: the vector is the SECOND datagram, sealed under
        // counter 1, which is also what proves the counter advances.
        _ = SMTPacket.seal(plaintext, direction: direction, sessionTag: keys.sessionTag)
        let datagram = try XCTUnwrap(
            SMTPacket.seal(plaintext, direction: direction, sessionTag: keys.sessionTag))

        XCTAssertEqual(datagram.smtHex,
                       "106200000000000197a994e89c72a402aad58804a5822a0168d97fe393aefa275679b3")
    }

    func testTheSessionTagIsTheLowByteOfTheSessionId() throws {
        let keys = try fixedKeys()
        XCTAssertEqual(keys.sessionTag, UInt8(keys.sessionId & 0xFF))
        XCTAssertEqual(keys.sessionTag, 0x62)
    }

    func testHostAndClientAuthDiffer() throws {
        let keys = try fixedKeys()
        XCTAssertEqual(keys.hostAuth.count, 12)
        XCTAssertEqual(keys.clientAuth.count, 12)
        XCTAssertNotEqual(keys.hostAuth, keys.clientAuth,
                          "one value proving both directions would prove nothing")
    }

    func testAWrongTokenDerivesDifferentKeys() throws {
        let clientPriv = try P256.KeyAgreement.PrivateKey(
            rawRepresentation: Data(repeating: 0x11, count: 32))
        let hostPriv = try P256.KeyAgreement.PrivateKey(
            rawRepresentation: Data(repeating: 0x22, count: 32))
        let secret = try clientPriv.sharedSecretFromKeyAgreement(with: hostPriv.publicKey)
            .withUnsafeBytes { Data($0) }

        func derive(token: String) -> MediaKeys? {
            MediaKeySchedule.derive(clientPublic: clientPriv.publicKey.x963Representation,
                                    hostPublic: hostPriv.publicKey.x963Representation,
                                    clientNonce: Data(repeating: 0xAA, count: 32),
                                    hostNonce: Data(repeating: 0xBB, count: 32),
                                    hostCount: 42, secret: secret, token: token)
        }
        let right = try XCTUnwrap(derive(token: "00112233445566778899aabbccddeeff"))
        let wrong = try XCTUnwrap(derive(token: "00112233445566778899aabbccddeef0"))
        // The token is INPUT KEY MATERIAL, not merely transcript, which is what
        // makes a stolen token useless against a session that has ended.
        XCTAssertNotEqual(right.hostAuth, wrong.hostAuth)
    }
}

final class SMTPacketTests: XCTestCase {

    private func direction(_ byte: UInt8) -> SMTDirection {
        SMTDirection(key: SymmetricKey(data: Data(repeating: byte, count: 32)),
                     fixed: Data(repeating: byte &+ 1, count: 6))
    }

    func testSealAndOpenRoundTrip() throws {
        let send = direction(0x01)
        let receive = direction(0x01)
        var window = SMTReplayWindow()
        let plaintext = Data([SMT.typeVideo]) + Data("hello".utf8)

        let datagram = try XCTUnwrap(SMTPacket.seal(plaintext, direction: send,
                                                    sessionTag: 0x5A))
        let opened = try XCTUnwrap(SMTPacket.open(datagram, direction: receive,
                                                  window: &window))
        XCTAssertEqual(opened.0, plaintext)
        XCTAssertEqual(opened.1, 0)
        XCTAssertEqual(datagram.count, plaintext.count + SMT.overhead)
    }

    func testTheHeaderIsAuthenticated() throws {
        let send = direction(0x02)
        let receive = direction(0x02)
        var window = SMTReplayWindow()
        var datagram = try XCTUnwrap(SMTPacket.seal(Data([SMT.typePing]),
                                                    direction: send, sessionTag: 0x11))
        // Flip the session tag. It is a demux hint and never an authority, and
        // the reason it can never become one is that it is the AAD.
        datagram[datagram.startIndex + 1] ^= 0xFF
        XCTAssertNil(SMTPacket.open(datagram, direction: receive, window: &window))
    }

    /// Another session's tag is turned away before any GCM verify, and the
    /// right one still has to authenticate. Nothing is recorded for a turned
    /// away datagram, so the genuine one with the same counter still opens.
    func testAnotherSessionsTagIsTurnedAwayFirst() throws {
        let send = direction(0x05)
        let receive = direction(0x05)
        var window = SMTReplayWindow()
        let datagram = try XCTUnwrap(SMTPacket.seal(Data([SMT.typePing]),
                                                    direction: send, sessionTag: 0x42))
        XCTAssertNil(SMTPacket.open(datagram, direction: receive, window: &window,
                                    sessionTag: 0x43))
        XCTAssertNotNil(SMTPacket.open(datagram, direction: receive, window: &window,
                                       sessionTag: 0x42))
        // A forgery carrying the right tag still fails its tag.
        var forged = try XCTUnwrap(SMTPacket.seal(Data([SMT.typePing]),
                                                  direction: direction(0x06), sessionTag: 0x42))
        forged[forged.startIndex + 2] = 0xFF
        XCTAssertNil(SMTPacket.open(forged, direction: receive, window: &window,
                                    sessionTag: 0x42))
    }

    func testAnotherKeyCannotOpenIt() throws {
        let send = direction(0x03)
        let other = direction(0x04)
        var window = SMTReplayWindow()
        let datagram = try XCTUnwrap(SMTPacket.seal(Data([SMT.typePing]),
                                                    direction: send, sessionTag: 0))
        XCTAssertNil(SMTPacket.open(datagram, direction: other, window: &window))
    }

    func testTheCounterAdvancesAndIsOnTheWire() throws {
        let send = direction(0x05)
        var seen: [UInt64] = []
        for _ in 0..<3 {
            let datagram = try XCTUnwrap(SMTPacket.seal(Data([SMT.typePing]),
                                                        direction: send, sessionTag: 0))
            seen.append(SMTPacket.readBE([UInt8](datagram)[2..<8]))
        }
        XCTAssertEqual(seen, [0, 1, 2])
    }
}

final class SMTReplayWindowTests: XCTestCase {

    func testARepeatIsRejected() {
        var window = SMTReplayWindow()
        XCTAssertFalse(window.seenOrTooOld(7))
        window.record(7)
        XCTAssertTrue(window.seenOrTooOld(7))
    }

    func testReorderingWithinTheWindowIsAccepted() {
        var window = SMTReplayWindow()
        window.record(100)
        // 98 arrived late, which is reordering rather than replay.
        XCTAssertFalse(window.seenOrTooOld(98))
        window.record(98)
        XCTAssertTrue(window.seenOrTooOld(98))
        XCTAssertFalse(window.seenOrTooOld(99))
    }

    func testAnythingOlderThanTheWindowIsRejected() {
        var window = SMTReplayWindow()
        window.record(5000)
        XCTAssertTrue(window.seenOrTooOld(5000 - 1024))
        XCTAssertFalse(window.seenOrTooOld(5000 - 1023))
    }

    func testASlideDoesNotForgetTheRecentPast() {
        var window = SMTReplayWindow()
        window.record(10)
        window.record(11)
        window.record(500)
        XCTAssertTrue(window.seenOrTooOld(10))
        XCTAssertTrue(window.seenOrTooOld(11))
        XCTAssertFalse(window.seenOrTooOld(12))
    }

    /// The slide works a word at a time, with a carry between words. Checked
    /// against the obvious model — a set of everything recorded — across
    /// reordering, word-boundary shifts and jumps past the whole window.
    func testTheWindowAgreesWithASetOfEverythingRecorded() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<20 {
            var window = SMTReplayWindow()
            var recorded = Set<UInt64>()
            var highest: UInt64 = 0
            var next: UInt64 = 2000
            for _ in 0..<3000 {
                switch UInt8.random(in: 0..<10, using: &generator) {
                case 0: next += UInt64.random(in: 60...70, using: &generator)
                case 1: next += UInt64.random(in: 1000...1100, using: &generator)
                case 2...4: next -= min(next, UInt64.random(in: 1...200, using: &generator))
                default: next += 1
                }
                let expected = recorded.contains(next)
                    || (!recorded.isEmpty && next + 1024 <= highest)
                XCTAssertEqual(window.seenOrTooOld(next), expected, "counter \(next)")
                if !expected {
                    window.record(next)
                    recorded.insert(next)
                    highest = max(highest, next)
                }
            }
        }
    }
}

final class VideoReassemblyTests: XCTestCase {

    private func fragment(frameId: UInt32, offset: Int, payload: Data,
                          start: Bool, end: Bool, idr: Bool = false,
                          captureUs: UInt32 = 1234) -> Data {
        var packet = Data(capacity: 16 + payload.count)
        packet.append(SMT.typeVideo)
        var flags: UInt8 = 0
        if start { flags |= SMT.flagFrameStart }
        if end { flags |= SMT.flagFrameEnd }
        if idr { flags |= SMT.flagIdr }
        packet.append(flags)
        packet.append(0xF0)
        packet.append(0)
        packet.append(SMTPacket.be(UInt64(frameId), 4))
        packet.append(SMTPacket.be(UInt64(offset), 3))
        packet.append(0)
        packet.append(SMTPacket.be(UInt64(captureUs), 4))
        packet.append(payload)
        return packet
    }

    func testOneFragmentIsOnePicture() {
        let reassembler = VideoReassembler()
        var pictures: [VideoReassembler.Picture] = []
        reassembler.onPicture = { pictures.append($0) }

        let payload = Data((0..<200).map { UInt8($0 % 251) })
        reassembler.ingest(fragment(frameId: 1, offset: 0, payload: payload,
                                    start: true, end: true, idr: true))
        XCTAssertEqual(pictures.count, 1)
        XCTAssertEqual(pictures.first?.bytes, payload)
        XCTAssertEqual(pictures.first?.isIdr, true)
        XCTAssertEqual(pictures.first?.frameId, 1)
    }

    /// Bytes past the picture's end are not this picture's: a fragment from
    /// past the 3-byte offset, wrapped round to the start, or a stray. Such a
    /// picture is never handed to the decoder as complete.
    func testAPictureWithBytesPastItsEndIsNotComplete() {
        let reassembler = VideoReassembler()
        var pictures = 0
        reassembler.onPicture = { _ in pictures += 1 }
        let chunk = Data(repeating: 1, count: 1000)
        reassembler.ingest(fragment(frameId: 1, offset: 0, payload: chunk, start: true, end: false))
        reassembler.ingest(fragment(frameId: 1, offset: 1000, payload: chunk, start: false, end: false))
        // A last fragment that ends the picture short of what already arrived.
        reassembler.ingest(fragment(frameId: 1, offset: 0, payload: Data(repeating: 2, count: 500),
                                    start: false, end: true))
        XCTAssertEqual(pictures, 0, "a picture with bytes past its end was emitted")
    }

    /// A host sending a fragment of picture after picture, none ever ending,
    /// no longer holds them all until the idle timeout: past
    /// `maxAssemblies` the oldest are given up, and said to be damaged.
    func testOnlySoManyPicturesAreAssembledAtOnce() {
        let reassembler = VideoReassembler()
        var damaged: [UInt32] = []
        reassembler.onDamaged = { damaged.append($0) }
        let payload = Data(repeating: 3, count: 100)
        for id in UInt32(1)...100 {
            reassembler.ingest(fragment(frameId: id, offset: 0, payload: payload,
                                        start: true, end: false))
        }
        XCTAssertEqual(reassembler.assemblingCount, VideoReassembler.maxAssemblies)
        XCTAssertEqual(damaged, Array(UInt32(1)...UInt32(100 - VideoReassembler.maxAssemblies)))
    }

    /// And each reaching for the far end of the 24-bit offset no longer makes
    /// a 16 MiB buffer apiece: the bytes held between them stay capped.
    func testTheBytesHeldBetweenPicturesAreCapped() {
        let reassembler = VideoReassembler()
        let payload = Data(repeating: 4, count: 100)
        let farEnd = (1 << 24) - 200
        // Seven is enough to pass the cap (96 MiB is six of them at 16 MiB),
        // and each costs a 16 MiB buffer filled byte by byte in a debug build.
        for id in UInt32(1)...7 {
            reassembler.ingest(fragment(frameId: id, offset: farEnd, payload: payload,
                                        start: false, end: false))
            XCTAssertLessThanOrEqual(reassembler.bufferedBytes, VideoReassembler.maxBufferedBytes)
        }
        XCTAssertGreaterThan(reassembler.assemblingCount, 0)
    }

    /// Even a tiny fragment at offset 0 takes a 512 KiB initial buffer without
    /// hitting the growth branch; when existing assemblies already fill
    /// `maxBufferedBytes`, room is made before installing it.
    func testInitialBufferAllocationRespectsMaxBufferedBytes() {
        let reassembler = VideoReassembler()
        let payload = Data(repeating: 4, count: 100)
        let farEnd = (16 << 20) - payload.count
        // Six 16 MiB assemblies fill the exact 96 MiB cap.
        for id in UInt32(1)...6 {
            reassembler.ingest(fragment(frameId: id, offset: farEnd, payload: payload,
                                        start: false, end: false))
        }
        XCTAssertEqual(reassembler.bufferedBytes, VideoReassembler.maxBufferedBytes)

        // Frame 7 needs only 100 bytes at offset 0, so it never grows past
        // its initial 512 KiB buffer.
        reassembler.ingest(fragment(frameId: 7, offset: 0, payload: payload,
                                    start: true, end: false))
        XCTAssertLessThanOrEqual(reassembler.bufferedBytes, VideoReassembler.maxBufferedBytes)
    }

    /// A recycled 16 MiB `spare` buffer taken by a small new frame is also
    /// budgeted against `maxBufferedBytes`.
    func testRecycledSixteenMegabyteSpareRespectsMaxBufferedBytes() {
        var now: UInt64 = 1_000_000_000
        let reassembler = VideoReassembler()
        reassembler.clock = { now }
        let payload = Data(repeating: 4, count: 100)

        // Frame 1 at t=0 allocates 16 MiB (16 MiB total).
        reassembler.ingest(fragment(frameId: 1, offset: (16 << 20) - payload.count, payload: payload,
                                    start: false, end: false))
        // At t=10 ms: four 16 MiB + 8 + 4 + 2 + 1 + 0.5 MiB = 79.5 MiB (95.5 MiB total).
        now += 10_000_000
        for id in UInt32(2)...5 {
            reassembler.ingest(fragment(frameId: id, offset: (16 << 20) - payload.count, payload: payload,
                                        start: false, end: false))
        }
        reassembler.ingest(fragment(frameId: 6, offset: (8 << 20) - payload.count, payload: payload,
                                    start: false, end: false))
        reassembler.ingest(fragment(frameId: 7, offset: (4 << 20) - payload.count, payload: payload,
                                    start: false, end: false))
        reassembler.ingest(fragment(frameId: 8, offset: (2 << 20) - payload.count, payload: payload,
                                    start: false, end: false))
        reassembler.ingest(fragment(frameId: 9, offset: (1 << 20) - payload.count, payload: payload,
                                    start: false, end: false))
        reassembler.ingest(fragment(frameId: 10, offset: 0, payload: payload,
                                    start: true, end: false))

        // At t=30 ms, only frame 1 times out (> 25 ms), recycling its 16 MiB
        // buffer into `spare` while 79.5 MiB remain buffered.
        now += 20_000_000
        reassembler.tick()
        XCTAssertEqual(reassembler.bufferedBytes, (79 << 20) + (512 << 10))

        // Grow existing frame 10 from 512 KiB to 4 MiB without touching `spare`
        // (total 83 MiB buffered, 16 MiB still sitting in `spare`).
        reassembler.ingest(fragment(frameId: 10, offset: (4 << 20) - payload.count, payload: payload,
                                    start: false, end: false))
        XCTAssertEqual(reassembler.bufferedBytes, 83 << 20)

        // Frame 11 takes the 16 MiB `spare`; without budgeting `takeBuffer()`,
        // bufferedBytes would jump to 99 MiB.
        reassembler.ingest(fragment(frameId: 11, offset: 0, payload: payload,
                                    start: true, end: false))
        XCTAssertLessThanOrEqual(reassembler.bufferedBytes, VideoReassembler.maxBufferedBytes)
    }

    /// With `repairs` enabled, filling an empty gap placeholder stays within
    /// `maxBufferedBytes` even if making room triggers `startOver()` and
    /// retires the placeholder itself.
    func testPlaceholderAssemblyInRepairsModeRespectsMaxBufferedBytes() {
        let reassembler = VideoReassembler(repairs: true)
        let payload = Data(repeating: 4, count: 100)
        let farEnd = (1 << 24) - 200

        // Complete an IDR so `nextDue = 2` and missing frame 2 becomes an empty
        // placeholder when frame 3 arrives.
        reassembler.ingest(fragment(frameId: 1, offset: 0, payload: payload,
                                    start: true, end: true, idr: true), counter: 1)
        for id in UInt32(3)...8 {
            reassembler.ingest(fragment(frameId: id, offset: farEnd, payload: payload,
                                        start: false, end: false), counter: UInt64(id))
            XCTAssertLessThanOrEqual(reassembler.bufferedBytes, VideoReassembler.maxBufferedBytes)
        }
        // Frame 2 arrives as a tiny fragment while the budget is already full.
        reassembler.ingest(fragment(frameId: 2, offset: 0, payload: payload,
                                    start: true, end: false), counter: 9)
        XCTAssertLessThanOrEqual(reassembler.bufferedBytes, VideoReassembler.maxBufferedBytes)
    }

    func testAPictureLostWholeIsReportedDamaged() {
        let reassembler = VideoReassembler()
        var damaged: [UInt32] = []
        reassembler.onDamaged = { damaged.append($0) }
        let payload = Data(repeating: 7, count: 100)

        reassembler.ingest(fragment(frameId: 1, offset: 0, payload: payload,
                                    start: true, end: true, idr: true))
        // 2 and 3 never arrive at all; 4 does.
        reassembler.ingest(fragment(frameId: 4, offset: 0, payload: payload,
                                    start: true, end: true))
        XCTAssertEqual(damaged, [2, 3])
        XCTAssertEqual(reassembler.damaged, 2)
    }

    func testAJumpOntoAnIdrIsNotDamage() {
        let reassembler = VideoReassembler()
        var damaged: [UInt32] = []
        reassembler.onDamaged = { damaged.append($0) }
        let payload = Data(repeating: 7, count: 100)

        reassembler.ingest(fragment(frameId: 1, offset: 0, payload: payload,
                                    start: true, end: true, idr: true))
        // The host dropped 2-4 itself and started over with an IDR.
        reassembler.ingest(fragment(frameId: 5, offset: 0, payload: payload,
                                    start: true, end: true, idr: true))
        XCTAssertEqual(damaged, [])
    }

    /// Frame IDs are 32-bit and monotonic within a session. A wrap from the
    /// maximum value back to zero must not be misread as a gap of four billion
    /// missing pictures.
    func testAWrapAroundFrameIdIsNotDamage() {
        let reassembler = VideoReassembler()
        var damaged: [UInt32] = []
        reassembler.onDamaged = { damaged.append($0) }
        let payload = Data(repeating: 7, count: 100)

        reassembler.ingest(fragment(frameId: UInt32.max, offset: 0, payload: payload,
                                    start: true, end: true, idr: true))
        reassembler.ingest(fragment(frameId: 0, offset: 0, payload: payload,
                                    start: true, end: true))
        reassembler.ingest(fragment(frameId: 1, offset: 0, payload: payload,
                                    start: true, end: true))
        XCTAssertEqual(damaged, [],
                       "a frame-id wrap must not look like a gap")
    }

    func testFragmentsReassembleByByteOffset() {
        let reassembler = VideoReassembler()
        var pictures: [VideoReassembler.Picture] = []
        reassembler.onPicture = { pictures.append($0) }

        let whole = Data((0..<3000).map { UInt8($0 % 251) })
        let first = whole.prefix(1432)
        let second = whole.dropFirst(1432).prefix(1432)
        let third = whole.dropFirst(2864)

        reassembler.ingest(fragment(frameId: 9, offset: 0, payload: first,
                                    start: true, end: false))
        reassembler.ingest(fragment(frameId: 9, offset: 1432, payload: second,
                                    start: false, end: false))
        XCTAssertTrue(pictures.isEmpty, "a picture must not close before its end flag")
        reassembler.ingest(fragment(frameId: 9, offset: 2864, payload: third,
                                    start: false, end: true))
        XCTAssertEqual(pictures.count, 1)
        XCTAssertEqual(pictures.first?.bytes, whole)
    }

    /// The offset is a BYTE offset, not a fragment index, so fragments that
    /// arrive backwards need no reordering machinery at all.
    func testFragmentsMayArriveOutOfOrder() {
        let reassembler = VideoReassembler()
        var pictures: [VideoReassembler.Picture] = []
        reassembler.onPicture = { pictures.append($0) }

        let whole = Data((0..<2000).map { UInt8(($0 * 7) % 251) })
        reassembler.ingest(fragment(frameId: 3, offset: 1000,
                                    payload: whole.dropFirst(1000),
                                    start: false, end: true))
        XCTAssertTrue(pictures.isEmpty)
        reassembler.ingest(fragment(frameId: 3, offset: 0, payload: whole.prefix(1000),
                                    start: true, end: false))
        XCTAssertEqual(pictures.count, 1)
        XCTAssertEqual(pictures.first?.bytes, whole)
    }

    func testAStragglerAfterCompletionIsIgnored() {
        let reassembler = VideoReassembler()
        var pictures = 0
        reassembler.onPicture = { _ in pictures += 1 }
        let payload = Data(repeating: 7, count: 64)
        reassembler.ingest(fragment(frameId: 4, offset: 0, payload: payload,
                                    start: true, end: true))
        reassembler.ingest(fragment(frameId: 4, offset: 0, payload: payload,
                                    start: true, end: true))
        XCTAssertEqual(pictures, 1, "a repeated fragment must not emit a second picture")
    }

    /// The closure timer runs from the LAST fragment, not the first: an IDR on a
    /// 20 Mbit/s path takes 80–160 ms to arrive, so a timer started at its first
    /// fragment declares it damaged before it has landed and asks for a bigger
    /// one. Nothing may be retired while fragments are still arriving.
    func testAnIncompletePictureIsNotRetiredWhileFragmentsArrive() {
        let reassembler = VideoReassembler()
        var damaged: [UInt32] = []
        reassembler.onDamaged = { damaged.append($0) }
        reassembler.ingest(fragment(frameId: 5, offset: 0,
                                    payload: Data(repeating: 1, count: 1432),
                                    start: true, end: false))
        reassembler.tick()
        XCTAssertTrue(damaged.isEmpty)
    }

    /// One lost datagram of a moving picture. The next picture finishes long
    /// before the idle timer could retire the broken one, and it used to reach
    /// the decoder first, decoded against a reference that never arrived. The
    /// broken one is now reported before the next is handed on, so whatever
    /// holds pictures back on damage is already holding when it arrives.
    func testAnOlderPictureStillOpenIsReportedBeforeANewerOneIsHandedOn() {
        let reassembler = VideoReassembler()
        var events: [String] = []
        reassembler.onPicture = { events.append("picture \($0.frameId)") }
        reassembler.onDamaged = { events.append("damaged \($0)") }
        let payload = Data(repeating: 7, count: 1432)

        reassembler.ingest(fragment(frameId: 1, offset: 0, payload: payload,
                                    start: true, end: true, idr: true))
        // Frame 2's second datagram is lost; frame 3 arrives whole.
        reassembler.ingest(fragment(frameId: 2, offset: 0, payload: payload,
                                    start: true, end: false))
        reassembler.ingest(fragment(frameId: 3, offset: 0, payload: payload,
                                    start: true, end: true))
        XCTAssertEqual(events, ["picture 1", "damaged 2", "picture 3"])
        XCTAssertEqual(reassembler.damaged, 1)

        // Retired for good: the missing datagram turning up late starts
        // nothing, and the idle timer has nothing left to report.
        reassembler.ingest(fragment(frameId: 2, offset: 1432, payload: payload,
                                    start: false, end: true))
        reassembler.tick()
        XCTAssertEqual(events, ["picture 1", "damaged 2", "picture 3"])
    }

    /// Nothing after an IDR refers to anything before it, so a broken picture
    /// older than an IDR that has arrived is not damage worth a keyframe. It is
    /// still counted, because it was lost, but it is not reported.
    func testAnIdrRetiresOlderPicturesWithoutReportingThem() {
        let reassembler = VideoReassembler()
        var events: [String] = []
        reassembler.onPicture = { events.append("picture \($0.frameId)") }
        reassembler.onDamaged = { events.append("damaged \($0)") }
        let payload = Data(repeating: 7, count: 1432)

        reassembler.ingest(fragment(frameId: 1, offset: 0, payload: payload,
                                    start: true, end: true, idr: true))
        reassembler.ingest(fragment(frameId: 2, offset: 0, payload: payload,
                                    start: true, end: false))
        reassembler.ingest(fragment(frameId: 3, offset: 0, payload: payload,
                                    start: true, end: true, idr: true))
        reassembler.tick()
        XCTAssertEqual(events, ["picture 1", "picture 3"])
        XCTAssertEqual(reassembler.damaged, 1)
    }

    /// Only OLDER pictures are given up on. A newer one still arriving when an
    /// older one finishes -- a datagram overtaken on the way -- is left to
    /// finish.
    func testANewerPictureStillOpenIsLeftToFinish() {
        let reassembler = VideoReassembler()
        var events: [String] = []
        reassembler.onPicture = { events.append("picture \($0.frameId)") }
        reassembler.onDamaged = { events.append("damaged \($0)") }
        let payload = Data(repeating: 7, count: 1432)

        reassembler.ingest(fragment(frameId: 1, offset: 0, payload: payload,
                                    start: true, end: true, idr: true))
        reassembler.ingest(fragment(frameId: 2, offset: 0, payload: payload,
                                    start: true, end: false))
        // Frame 3's first datagram overtakes frame 2's last.
        reassembler.ingest(fragment(frameId: 3, offset: 0, payload: payload,
                                    start: true, end: false))
        reassembler.ingest(fragment(frameId: 2, offset: 1432, payload: payload,
                                    start: false, end: true))
        reassembler.ingest(fragment(frameId: 3, offset: 1432, payload: payload,
                                    start: false, end: true))
        XCTAssertEqual(events, ["picture 1", "picture 2", "picture 3"])
    }

    /// Every fragment of an IDR still being built is announced, so a caller
    /// waiting for one can tell it is arriving. A straggler of a finished one,
    /// and a P-frame's fragments, are not.
    func testIdrFragmentsAreAnnouncedWhileTheyArrive() {
        let reassembler = VideoReassembler()
        var announced: [UInt32] = []
        reassembler.onIdrFragment = { announced.append($0) }
        let payload = Data(repeating: 7, count: 1432)

        reassembler.ingest(fragment(frameId: 1, offset: 0, payload: payload,
                                    start: true, end: false, idr: true))
        reassembler.ingest(fragment(frameId: 1, offset: 1432, payload: payload,
                                    start: false, end: true, idr: true))
        reassembler.ingest(fragment(frameId: 1, offset: 1432, payload: payload,
                                    start: false, end: true, idr: true))
        reassembler.ingest(fragment(frameId: 2, offset: 0, payload: payload,
                                    start: true, end: true))
        XCTAssertEqual(announced, [1, 1])
    }

    /// The buffer grows now, so "larger than the buffer" is no longer a
    /// condition — 512 KB was a starting size, not a limit, and a picture past
    /// it used to be dropped for ever. What is still a refusal is a picture
    /// larger than the ceiling the offset field can address at all.
    func testAPictureLargerThanTheCeilingIsReportedRatherThanCrashing() {
        let reassembler = VideoReassembler()
        var damaged: [UInt32] = []
        reassembler.onDamaged = { damaged.append($0) }
        reassembler.ingest(fragment(frameId: 6, offset: 16_777_000,
                                    payload: Data(repeating: 2, count: 1432),
                                    start: false, end: true))
        XCTAssertEqual(damaged, [6])
    }

    /// Completion must mean every byte is present, not that as many bytes as
    /// the picture is long have arrived. A duplicated fragment used to inflate
    /// the running total past the picture's length while a hole was still open,
    /// and the picture went to the decoder with zeroes where the missing
    /// fragment belonged — which decodes as a corrupt frame, not as an error.
    func testAnOverlappingFragmentDoesNotCompleteAPictureWithAHole() {
        let reassembler = VideoReassembler()
        var pictures: [VideoReassembler.Picture] = []
        reassembler.onPicture = { pictures.append($0) }

        let whole = Data((0..<2000).map { UInt8(($0 * 11) % 251) })
        reassembler.ingest(fragment(frameId: 11, offset: 0,
                                    payload: whole.prefix(1000),
                                    start: true, end: false))
        // The same fragment again. Summing lengths would call the picture
        // complete here even though 1000..1500 has never arrived.
        reassembler.ingest(fragment(frameId: 11, offset: 0,
                                    payload: whole.prefix(1000),
                                    start: true, end: false))
        reassembler.ingest(fragment(frameId: 11, offset: 1500,
                                    payload: whole.dropFirst(1500),
                                    start: false, end: true))
        XCTAssertTrue(pictures.isEmpty,
                      "1000 to 1500 never arrived; a repeat must not stand in for it")

        reassembler.ingest(fragment(frameId: 11, offset: 1000,
                                    payload: whole.dropFirst(1000).prefix(500),
                                    start: false, end: false))
        XCTAssertEqual(pictures.count, 1)
        XCTAssertEqual(pictures.first?.bytes, whole)
    }
}

final class SMTInputTests: XCTestCase {

    func testAnEventIsKindLengthBody() {
        let event = SMTInput.mouseButton(.right, pressed: true)
        XCTAssertEqual([UInt8](event), [SMTInput.Kind.button.rawValue, 2, 3, 1])
    }

    /// Absolute positions go on the wire as a fraction of the picture, so a
    /// window the host resizes needs no renegotiation for the pointer to keep
    /// landing in the right place.
    func testAbsolutePositionsAreNormalised() {
        let middle = SMTInput.mouseMoveAbsolute(x: 50, y: 25,
                                                referenceWidth: 100, referenceHeight: 50)
        let bytes = [UInt8](middle)
        XCTAssertEqual(bytes[0], SMTInput.Kind.mouseAbs.rawValue)
        XCTAssertEqual(bytes[1], 4)
        let nx = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        let ny = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
        XCTAssertEqual(nx, 32767)
        XCTAssertEqual(ny, 32767)
    }

    func testPositionsOutsideThePictureAreClamped() {
        let past = SMTInput.mouseMoveAbsolute(x: 500, y: -20,
                                              referenceWidth: 100, referenceHeight: 50)
        let bytes = [UInt8](past)
        XCTAssertEqual(UInt16(bytes[2]) << 8 | UInt16(bytes[3]), 65535)
        XCTAssertEqual(UInt16(bytes[4]) << 8 | UInt16(bytes[5]), 0)
    }

    func testDegenerateReferenceRectanglesDoNotDivideByZero() {
        let event = SMTInput.mouseMoveAbsolute(x: 10, y: 10,
                                               referenceWidth: 0, referenceHeight: 0)
        XCTAssertEqual(event.count, 6)
    }

    func testKeyEventsCarryTheVirtualKeyBigEndian() {
        let event = SMTInput.key(code: 0x1234, pressed: false, modifiers: [.control])
        XCTAssertEqual([UInt8](event),
                       [SMTInput.Kind.key.rawValue, 4, 0x12, 0x34, 0, 0x02])
    }

    func testScrollIsSignedAndBigEndian() {
        let up = SMTInput.scroll(amount: 120)
        XCTAssertEqual([UInt8](up), [SMTInput.Kind.scrollV.rawValue, 2, 0x00, 0x78])
        let down = SMTInput.scroll(amount: -120)
        XCTAssertEqual([UInt8](down), [SMTInput.Kind.scrollV.rawValue, 2, 0xFF, 0x88])
    }
}

/// The agent channel's own encryption. Its failure mode is the reason these
/// exist: a framing that is wrong produces garbage rather than an error, and a
/// crypto that is wrong produces a connection that drops for no stated reason.
final class ChannelCryptoTests: XCTestCase {

    /// Fixed scalars rather than random ones, so a failure is reproducible.
    private func channel(token: String = "00112233445566778899aabbccddeeff",
                         clientScalar: UInt8 = 0x11,
                         hostScalar: UInt8 = 0x22) throws -> ChannelCrypto {
        let clientPriv = try P256.KeyAgreement.PrivateKey(
            rawRepresentation: Data(repeating: clientScalar, count: 32))
        let hostPriv = try P256.KeyAgreement.PrivateKey(
            rawRepresentation: Data(repeating: hostScalar, count: 32))
        let secret = try clientPriv.sharedSecretFromKeyAgreement(with: hostPriv.publicKey)
        return try XCTUnwrap(ChannelCrypto(
            token: token,
            challenge: String(repeating: "ab", count: 32),
            clientNonce: String(repeating: "cd", count: 32),
            clientPublic: clientPriv.publicKey.x963Representation,
            hostPublic: hostPriv.publicKey.x963Representation,
            secret: secret.withUnsafeBytes { Data($0) }))
    }

    private func pair() throws -> (ChannelCrypto, ChannelCrypto) {
        // Both ends derive the same 100 bytes from the same inputs, and the two
        // directions are deliberately NOT symmetric -- so one object standing in
        // for both would pass a test that a real pair fails.
        (try channel(), try channel())
    }

    /// The keys and the first records, frozen, for the inputs `channel()`
    /// uses: token 00112233445566778899aabbccddeeff, the challenge "ab" and
    /// the nonce "cd" 32 times over as text, and the scalars 0x11 and 0x22
    /// repeated.
    ///
    /// Every other test here builds both ends from this one class, so it
    /// passes whatever the layout is -- and the Mac and the PC update
    /// separately, so a layout that moved on one end is every connection
    /// failing at the switch to the sealed channel. These bytes were not made
    /// by this code: they come from the host's layout as
    /// windows/SolStreamAgent/media/channel.cpp and smt.cpp have it, worked
    /// with the standard library's SHA-256 and HMAC and with P-256 and
    /// AES-256-GCM written out by hand and checked against the FIPS-197 and
    /// GCM specification vectors first:
    ///
    ///     salt = SHA256("SolStream channel v2" || challenge || cnonce || cpub || hpub)
    ///     okm  = HKDF(salt, Z || token, "SolStream channel keys v2", 100)
    ///     to the Mac: key okm[0..<32], nonce prefix okm[64..<70]
    ///     to the PC:  key okm[32..<64], nonce prefix okm[70..<76]
    ///     session tag okm[75], hostAuth okm[76..<88]
    ///     record = length(4) || 0x10 || tag || counter(6) || ciphertext || GCM tag(16)
    ///     nonce  = prefix(6) || counter(6), additional data = the 8 header bytes
    func testTheKeysAndTheFirstRecordsAreTheOnesTheHostDerives() throws {
        let mac = try channel()
        XCTAssertEqual(mac.hostAuth, "842e75f48658cb1383bf2fc1")

        // What this Mac writes, counters 0 and 1.
        XCTAssertEqual(try mac.seal(Data(#"{"cmd":"ping"}"#.utf8)).smtHex,
                       "00000026105c000000000000646be8918a102e6b734641332e838c211bfbfe4f9490"
                       + "eaa273aff3739bd4")
        XCTAssertEqual(try mac.seal(Data(#"{"cmd":"windows"}"#.utf8)).smtHex,
                       "00000029105c000000000001ce27b9a09854f0990de630f910dc4c7c0f00f6b74f83"
                       + "81f8819e11e951a5603538")

        // What the host writes, read as it arrives: two records in one buffer.
        let first = "00000027105c0000000000007df8147a28be7654250037e758ff078972ca7d62a2c8"
            + "808eed0e53b8d10323"
        let second = "00000031105c0000000000015399eef550faacd0a535aa6e243bfc7a5cbcb2d2de48"
            + "8ffed76f0d8c22a90607fcd7f26efea74f070d"
        var buffer = try XCTUnwrap(Data(smtHex: first + second))
        XCTAssertEqual(try mac.open(from: &buffer), Data(#"{"type":"pong"}"#.utf8))
        XCTAssertEqual(try mac.open(from: &buffer), Data(#"{"type":"windowsChanged"}"#.utf8))
        XCTAssertTrue(buffer.isEmpty)

        // And the stand-in the loopback tests play the host with writes the
        // same bytes, so what they prove is about the real framing.
        let host = try channel()
        XCTAssertEqual(try host.sealAsHost(Data(#"{"type":"pong"}"#.utf8)).smtHex, first)
        XCTAssertEqual(try host.sealAsHost(Data(#"{"type":"windowsChanged"}"#.utf8)).smtHex, second)
    }

    /// The points the frozen bytes were worked from are the ones these
    /// scalars give, so the vector and `channel()` start from the same place.
    func testTheFrozenVectorsPointsAreTheScalarsOwn() throws {
        let client = try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 0x11, count: 32))
        let host = try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 0x22, count: 32))
        XCTAssertEqual(client.publicKey.x963Representation.smtHex,
                       "040217e617f0b6443928278f96999e69a23a4f2c152bdf6d6cdf66e5b80282d4ed"
                       + "194a7debcb97712d2dda3ca85aa8765a56f45fc758599652f2897c65306e5794")
        XCTAssertEqual(host.publicKey.x963Representation.smtHex,
                       "04d65a93977caa3d1b081852ff57a79e465f1660577304baead505dd3a48589cf3"
                       + "50185e895372df6221ea3a137557e473fddb6755f05bd507c3c533fce9c91285")
    }

    /// A different ephemeral key gives different channel keys, which is the
    /// whole of what forward secrecy buys: the token alone is not enough to
    /// reconstruct a session whose ephemeral half was thrown away.
    func testTheEphemeralKeyChangesTheChannelKeys() throws {
        let a = try channel(clientScalar: 0x11)
        let b = try channel(clientScalar: 0x33)
        XCTAssertNotEqual(a.hostAuth, b.hostAuth)
    }

    /// And the token still has to be right, so an eavesdropper who watched the
    /// whole Diffie-Hellman in the clear still derives nothing.
    func testTheTokenIsStillRequired() throws {
        let right = try channel()
        let wrong = try channel(token: "00112233445566778899aabbccddeef0")
        XCTAssertNotEqual(right.hostAuth, wrong.hostAuth)
    }

    func testARecordSealedForTheHostDoesNotOpenAsOneFromIt() throws {
        let (client, _) = try pair()
        var record = try client.seal(Data("{\"cmd\":\"ping\"}".utf8))
        // This is the client's own record, which only the HOST can open. Feeding
        // it back to the client must fail: one key for both directions would let
        // a datagram be replayed into the direction it came from.
        XCTAssertThrowsError(try client.open(from: &record))
    }

    func testAPartialRecordIsNotAnError() throws {
        let (client, _) = try pair()
        let record = try client.seal(Data("{\"cmd\":\"ping\"}".utf8))
        // Waiting for the rest of a record is the normal case on a stream
        // socket, and must be distinguishable from a record that is wrong.
        var buffer = Data(record.prefix(record.count - 1))
        XCTAssertNil(try client.open(from: &buffer))
        XCTAssertEqual(buffer.count, record.count - 1, "nothing may be consumed yet")
    }

    func testTamperingWithTheCiphertextIsFatal() throws {
        let (client, _) = try pair()
        var record = try client.seal(Data("{\"cmd\":\"ping\"}".utf8))
        record[record.count - 1] ^= 0x01
        var buffer = record
        XCTAssertThrowsError(try client.open(from: &buffer))
    }

    func testAnAbsurdLengthIsRejectedRatherThanAllocated() throws {
        let (client, _) = try pair()
        // Four bytes of 0xFF is a four-gigabyte record. A length is the one
        // field an attacker controls before any authentication happens.
        var buffer = Data([0xFF, 0xFF, 0xFF, 0xFF]) + Data(repeating: 0, count: 32)
        XCTAssertThrowsError(try client.open(from: &buffer))
    }

    func testAMessageLargerThanTheCapIsRefused() throws {
        let (client, _) = try pair()
        let huge = Data(repeating: 0x41, count: ChannelCrypto.maxMessage + 1)
        XCTAssertThrowsError(try client.seal(huge))
    }

    /// A record the host seals and then does not send costs it the connection.
    ///
    /// This is the exact shape of the bug that ended a paired session: a SECOND
    /// Mac connected, the host refused it with a `busy` line, and the refusal
    /// was sealed with the FIRST Mac's keys — advancing its counter — before
    /// being written down the second Mac's socket. The first Mac never saw that
    /// record, so everything after it was one counter ahead of what it expected.
    ///
    /// The strictness is deliberate and worth keeping: TCP delivers in order and
    /// exactly once, so the next counter is known rather than guessed, and a
    /// channel that shrugged at a gap would let an attacker silence a message at
    /// a time. The fix therefore belongs on the host, which must not seal
    /// anything it is not about to deliver.
    func testASkippedRecordIsFatalRatherThanTolerated() throws {
        let client = try channel()
        _ = try client.sealAsHost(Data("{\"type\":\"busy\"}".utf8))  // sent elsewhere
        var delivered = try client.sealAsHost(Data("{\"type\":\"window\"}".utf8))
        XCTAssertThrowsError(try client.open(from: &delivered))
    }

    /// And the companion, so the test above is known to be failing on the gap
    /// rather than on anything else about a host-sealed record.
    func testConsecutiveRecordsOpenInOrder() throws {
        let client = try channel()
        let first = Data("{\"type\":\"hello\"}".utf8)
        let second = Data("{\"type\":\"window\"}".utf8)
        var stream = try client.sealAsHost(first)
        stream += try client.sealAsHost(second)
        XCTAssertEqual(try client.open(from: &stream), first)
        XCTAssertEqual(try client.open(from: &stream), second)
        XCTAssertTrue(stream.isEmpty)
    }

    /// The clipboard is allowed 256 KB, and a two-byte length prefix would have
    /// capped a record at 64 KB — dropping the connection on a large paste, in
    /// the encrypted path only.
    func testAClipboardSizedMessageFits() throws {
        let (client, _) = try pair()
        let clipboard = Data(repeating: 0x42, count: 256 * 1024)
        let record = try client.seal(clipboard)
        XCTAssertEqual(record.count, 4 + clipboard.count + SMT.overhead)
    }
}
