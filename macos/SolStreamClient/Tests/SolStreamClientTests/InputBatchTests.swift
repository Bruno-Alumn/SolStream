import XCTest
@testable import MediaSession

/// The Mac's input datagram against `tests/input-vector`, which the host's
/// TestInputVector reads too: the two programs agree on every byte of it.
final class InputBatchTests: XCTestCase {
    private func vector() throws -> Data {
        // Tests/SolStreamClientTests/InputBatchTests.swift -> the repository root.
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tests/input-vector/batch.hex")
        let digits = try String(contentsOf: file, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .flatMap { $0.prefix { $0 != "#" }.filter(\.isHexDigit) }
        XCTAssertEqual(digits.count % 2, 0)
        return Data(stride(from: 0, to: digits.count - 1, by: 2).compactMap {
            UInt8(String(digits[$0...$0 + 1]), radix: 16)
        })
    }

    func testTheDatagramIsTheOneTheHostReads() throws {
        var blobs = [
            SMTInput.mouseMoveAbsolute(x: 1, y: 1, referenceWidth: 2, referenceHeight: 2),
            SMTInput.mouseButton(.left, pressed: true),
            SMTInput.scanKey(code: 0x1E, pressed: true, modifiers: .capsLock, character: "é"),
        ]
        blobs += SMTInput.text("😀")
        blobs += [
            SMTInput.scroll(amount: -120),
            SMTInput.scanKey(code: 0x1E, pressed: false, modifiers: .capsLock),
            SMTInput.mouseButton(.left, pressed: false),
        ]
        let events = blobs.enumerated().map { (seq: UInt32(0x102 + $0.offset), blob: $0.element) }
        let packet = MediaClient.inputPacket(events, whole: true)
        XCTAssertEqual(packet, try vector())

        // Not whole says so in the flags and changes nothing else.
        var cut = try vector()
        cut[2] = 0
        XCTAssertEqual(MediaClient.inputPacket(events, whole: false), cut)
    }
}
