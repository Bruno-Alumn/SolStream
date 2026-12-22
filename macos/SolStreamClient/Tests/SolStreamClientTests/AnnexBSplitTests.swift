import XCTest
@testable import MediaSession

/// The splitter every picture goes through on its way to the decoder, held
/// to the one it replaced: the same units, byte for byte, for every input. A
/// unit one byte out is a black or torn stream with nothing in a log.
final class AnnexBSplitTests: XCTestCase {

    /// The splitter as it was, asking each byte whether a start code begins
    /// there. Slow and plainly right; kept as what the fast one must match.
    private func reference(_ data: Data) -> [Range<Int>] {
        let base = data.startIndex
        return data.withUnsafeBytes { bytes -> [Range<Int>] in
            var units: [Range<Int>] = []
            let count = bytes.count
            guard count > 4 else { return units }

            func startCodeLength(at index: Int) -> Int {
                guard index + 3 <= count else { return 0 }
                if bytes[index] == 0 && bytes[index + 1] == 0 {
                    if bytes[index + 2] == 1 { return 3 }
                    if index + 4 <= count && bytes[index + 2] == 0 && bytes[index + 3] == 1 { return 4 }
                }
                return 0
            }

            var index = 0
            while index < count, startCodeLength(at: index) == 0 { index += 1 }
            while index < count {
                let prefix = startCodeLength(at: index)
                guard prefix > 0 else { break }
                let nalStart = index + prefix
                var nalEnd = nalStart
                while nalEnd < count, startCodeLength(at: nalEnd) == 0 { nalEnd += 1 }
                if nalEnd > nalStart {
                    units.append((base + nalStart)..<(base + nalEnd))
                }
                index = nalEnd
            }
            return units
        }
    }

    private func units(_ bytes: [UInt8]) -> [[UInt8]] {
        let data = Data(bytes)
        return VideoNAL.splitAnnexB(data).map { Array(data[$0]) }
    }

    func testTheEdgesByHand() {
        XCTAssertEqual(units([]), [])
        XCTAssertEqual(units([0, 0, 1, 0x65]), [], "four bytes or fewer is nothing, as before")
        XCTAssertEqual(units([0, 0, 1, 0x65, 0x88]), [[0x65, 0x88]])
        XCTAssertEqual(units([9, 9, 0, 0, 1, 0x65, 0x88]), [[0x65, 0x88]],
                       "what comes before the first start code is not a unit")
        XCTAssertEqual(units([0, 0, 1, 0x67, 0, 0, 1]), [[0x67]],
                       "a start code at the very end has no unit")
        XCTAssertEqual(units([0, 0, 1, 0x67, 0, 0, 0, 1, 0x68]), [[0x67], [0x68]],
                       "a four-byte code takes its leading zero")
        XCTAssertEqual(units([0, 0, 1, 0x67, 0, 0, 0, 0, 1, 0x68]), [[0x67, 0], [0x68]],
                       "and only one of them")
        XCTAssertEqual(units([0, 0, 1, 0, 0, 1, 0x68]), [[0x68]],
                       "a start code does not borrow a zero from the one before it")
        XCTAssertEqual(units([0, 0, 1, 0, 0, 0, 1, 0x68]), [[0x68]])
        XCTAssertEqual(units([0, 0, 1, 0x67, 0, 1, 0, 0]), [[0x67, 0, 1, 0, 0]],
                       "one zero and a one is not a start code")
        XCTAssertEqual(units([1, 1, 1, 1, 1, 1]), [])
    }

    /// Every input of up to ten bytes drawn from 00, 01 and 02: every way
    /// start codes can touch, overlap and run into either end.
    func testMatchesTheOldSplitterOnEveryShortInput() {
        for length in 0...10 {
            var total = 1
            for _ in 0..<length { total *= 3 }
            for value in 0..<total {
                var rest = value
                var bytes = [UInt8](repeating: 0, count: length)
                for index in 0..<length {
                    bytes[index] = UInt8(rest % 3)
                    rest /= 3
                }
                let data = Data(bytes)
                let got = VideoNAL.splitAnnexB(data)
                if got != reference(data) {
                    XCTFail("\(bytes): \(got), was \(reference(data))")
                    return
                }
            }
        }
    }

    /// Longer ones at random, and as a slice whose indices do not start at
    /// zero, which is what the ranges are in.
    func testMatchesTheOldSplitterOnRandomInputAndOnSlices() {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 33
        }
        let alphabet: [UInt8] = [0, 0, 0, 1, 1, 2, 0x65]
        for round in 0..<20000 {
            let length = Int(next() % 200)
            let bytes = (0..<length).map { _ in alphabet[Int(next() % UInt64(alphabet.count))] }
            let whole = Data([0, 0, 1, 9] + bytes + [0, 0, 1])
            let slice = whole[4..<(4 + length)]
            XCTAssertEqual(slice.startIndex, 4)
            for data in [Data(bytes), slice] {
                let got = VideoNAL.splitAnnexB(data)
                if got != reference(data) {
                    XCTFail("round \(round), \(bytes): \(got), was \(reference(data))")
                    return
                }
                for unit in got {
                    XCTAssertTrue(unit.lowerBound >= data.startIndex && unit.upperBound <= data.endIndex)
                }
            }
        }
    }

    /// A picture's worth of bytes that look like coded video: mostly not
    /// zero, with start codes far apart.
    func testMatchesTheOldSplitterOnAPictureSizedInput() {
        var bytes = [UInt8]()
        for unit in 0..<6 {
            bytes += unit % 2 == 0 ? [0, 0, 0, 1] : [0, 0, 1]
            bytes += (0..<7000).map { UInt8(($0 * 31 + unit) % 251) }
        }
        let data = Data(bytes)
        let got = VideoNAL.splitAnnexB(data)
        XCTAssertEqual(got, reference(data))
        XCTAssertGreaterThanOrEqual(got.count, 6)
    }
}
