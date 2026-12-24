import XCTest
@testable import MediaSession
@testable import AgentChannel

/// Asking the host for the lost part of a picture: the request's bytes, when a
/// gap is a loss, and what waits for the answer and for how long.
final class VideoRepairTests: XCTestCase {

    // MARK: - The request

    /// `tests/resend-vector`, which the host's TestResendVector reads too.
    private func vector() throws -> Data {
        // Tests/SolStreamClientTests/VideoRepairTests.swift -> the repository root.
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tests/resend-vector/request.hex")
        let digits = try String(contentsOf: file, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
            .flatMap { $0.prefix { $0 != "#" }.filter(\.isHexDigit) }
        return Data(stride(from: 0, to: digits.count - 1, by: 2).compactMap {
            UInt8(String(digits[$0...$0 + 1]), radix: 16)
        })
    }

    func testTheRequestIsTheOneTheHostReads() throws {
        XCTAssertEqual(VideoRepair.requests([
            VideoRange(frameId: 0x102, start: 1212, end: 2424),
            VideoRange(frameId: 0x102, start: 4848, end: VideoRepair.toEnd),
            VideoRange(frameId: 0x104, start: 0, end: VideoRepair.toEnd),
        ]), [try vector()])
    }

    func testMoreRangesThanOneRequestHoldsTakeAnother() {
        let ranges = (0..<70).map { VideoRange(frameId: 1, start: $0 * 10, end: $0 * 10 + 1) }
        let requests = VideoRepair.requests(ranges)
        XCTAssertEqual(requests.map { Int($0[1]) }, [32, 32, 6])
        XCTAssertEqual(requests.map(\.count), [324, 324, 64])
        XCTAssertEqual(VideoRepair.requests([]), [])
    }

    func testTheHostSaysWhetherItSendsAgain() {
        XCTAssertTrue(AgentConnection.resendsVideo(inReply: ["resend": 1]))
        XCTAssertFalse(AgentConnection.resendsVideo(inReply: ["rateCap": 1]), "an older host")
        XCTAssertFalse(AgentConnection.resendsVideo(inReply: ["resend": 0]))
    }

    func testTheWaitsFollowTheRoundTrip() {
        XCTAssertEqual(VideoRepair.reaskMs(roundTripMs: 1), 11)
        XCTAssertEqual(VideoRepair.reaskMs(roundTripMs: 30), 40)
        XCTAssertEqual(VideoRepair.giveUpMs(roundTripMs: 1), 44)
        XCTAssertEqual(VideoRepair.giveUpMs(roundTripMs: 30), 160)
        XCTAssertEqual(VideoRepair.giveUpMs(roundTripMs: 100), 200)
        // Always long enough for one answer.
        XCTAssertEqual(VideoRepair.giveUpMs(roundTripMs: 400), 500)
        XCTAssertEqual(VideoRepair.giveUpMs(roundTripMs: nil), 200)
    }

    // MARK: - A reassembler with its own clock

    private final class Bench {
        let reassembler: VideoReassembler
        var events: [String] = []
        var asked: [VideoRange] = []
        private var nanos: UInt64 = 5_000_000_000
        private var counter: UInt64 = 100

        init(repairs: Bool = true, roundTripMs: Double? = 30) {
            reassembler = VideoReassembler(repairs: repairs)
            reassembler.roundTripMs = roundTripMs
            reassembler.clock = { [unowned self] in nanos }
            reassembler.onPicture = { [unowned self] picture in
                events.append("picture \(picture.frameId)")
                XCTAssertEqual(picture.bytes, Self.bytes(picture.frameId, picture.bytes.count / 100))
            }
            reassembler.onDamaged = { [unowned self] in events.append("damaged \($0)") }
            reassembler.onMissing = { [unowned self] in asked += $0 }
        }

        static func bytes(_ frameId: UInt32, _ parts: Int) -> Data {
            Data((0..<parts).flatMap { [UInt8](repeating: UInt8(truncatingIfNeeded: Int(frameId) * 7 + $0 + 1),
                                               count: 100) })
        }

        func wait(_ milliseconds: Double) { nanos += UInt64(milliseconds * 1e6) }

        /// Time passing with nothing arriving, as the receive loop sees it.
        func quiet(_ milliseconds: Double) {
            for _ in 0..<Int(milliseconds / 5) {
                wait(5)
                reassembler.tick()
            }
        }

        /// Part `part` of a picture of `parts` hundred-byte datagrams. `lost`
        /// ones use up a packet counter and never arrive.
        func send(_ frameId: UInt32, _ part: Int, of parts: Int, idr: Bool = false,
                  again: Bool = false, lost: Bool = false) {
            counter += 1
            wait(0.4)
            if lost { return }
            arrive(frameId, part, of: parts, idr: idr, again: again, counter: counter)
        }

        func arrive(_ frameId: UInt32, _ part: Int, of parts: Int, idr: Bool = false,
                    again: Bool = false, counter: UInt64) {
            var flags: UInt8 = 0
            if part == 0 { flags |= SMT.flagFrameStart }
            if part == parts - 1 { flags |= SMT.flagFrameEnd }
            if idr { flags |= SMT.flagIdr }
            if again { flags |= SMT.flagResent }
            var packet = Data([SMT.typeVideo, flags, 0xF0, 0])
            packet.append(SMTPacket.be(UInt64(frameId), 4))
            packet.append(SMTPacket.be(UInt64(part * 100), 3))
            packet.append(contentsOf: [0, 0, 0, 0, 0])
            packet.append(Self.bytes(frameId, parts)[part * 100..<part * 100 + 100])
            reassembler.ingest(packet, counter: counter)
        }

        func whole(_ frameId: UInt32, of parts: Int = 1, idr: Bool = false, losing: Set<Int> = []) {
            for part in 0..<parts {
                send(frameId, part, of: parts, idr: idr, lost: losing.contains(part))
            }
        }
    }

    private func range(_ frameId: UInt32, _ start: Int, _ end: Int) -> VideoRange {
        VideoRange(frameId: frameId, start: start, end: end)
    }

    /// The case this is for: one datagram lost, the ones behind it wait, and
    /// all are handed on in order once it has come.
    func testALostDatagramIsAskedForAndThePicturesBehindItWait() {
        let bench = Bench()
        bench.whole(1, idr: true)
        bench.whole(2, of: 6, losing: [1])
        XCTAssertEqual(bench.asked, [range(2, 100, 200)], "three sent after it have come")
        bench.whole(3, of: 2)
        bench.whole(4, of: 2)
        XCTAssertEqual(bench.events, ["picture 1"])
        bench.send(2, 1, of: 6, again: true)
        XCTAssertEqual(bench.events, ["picture 1", "picture 2", "picture 3", "picture 4"])
        XCTAssertEqual(bench.asked.count, 1)
        XCTAssertEqual(bench.reassembler.asked, 1)
        XCTAssertEqual(bench.reassembler.repaired, 1)
        XCTAssertEqual(bench.reassembler.damaged, 0)
        XCTAssertFalse(bench.reassembler.needsClock)
    }

    /// A datagram overtaken by one or two others is late, not lost.
    func testADatagramOvertakenIsNotAskedFor() {
        let bench = Bench()
        bench.whole(1, idr: true)
        bench.send(2, 0, of: 4)
        bench.arrive(2, 2, of: 4, counter: 104)
        bench.arrive(2, 3, of: 4, counter: 105)
        XCTAssertEqual(bench.asked, [])
        bench.arrive(2, 1, of: 4, counter: 103)
        XCTAssertEqual(bench.events, ["picture 1", "picture 2"])
        XCTAssertEqual(bench.asked, [])
        XCTAssertEqual(bench.reassembler.repaired, 0)

        // Across two pictures as well: the later one waits for the earlier.
        bench.send(3, 0, of: 2)
        bench.arrive(4, 0, of: 1, counter: 108)
        XCTAssertEqual(bench.events.last, "picture 2")
        bench.arrive(3, 1, of: 2, counter: 107)
        XCTAssertEqual(bench.events.suffix(2), ["picture 3", "picture 4"])
        XCTAssertEqual(bench.asked, [])
    }

    /// Too few come after it to tell by, so the clock does.
    func testAGapNearTheEndIsAskedForAfterAFewMilliseconds() {
        let bench = Bench()
        bench.whole(1, idr: true)
        bench.whole(2, of: 4, losing: [2])
        XCTAssertEqual(bench.asked, [])
        bench.quiet(5)
        XCTAssertEqual(bench.asked, [range(2, 200, 300)])
    }

    /// The last datagrams of a picture, with nothing after them to show the
    /// gap: the quiet does, and the length is not known.
    func testALostTailIsNoticedByTheQuiet() {
        let bench = Bench()
        bench.whole(1, idr: true)
        bench.whole(2, of: 5, losing: [3, 4])
        bench.quiet(5)
        XCTAssertEqual(bench.asked, [])
        bench.quiet(5)
        XCTAssertEqual(bench.asked, [range(2, 300, VideoRepair.toEnd)])
        bench.send(2, 3, of: 5, again: true)
        bench.send(2, 4, of: 5, again: true)
        XCTAssertEqual(bench.events, ["picture 1", "picture 2"])
    }

    /// Or a later picture does, sooner.
    func testALostTailIsNoticedByTheNextPicture() {
        let bench = Bench()
        bench.whole(1, idr: true)
        bench.whole(2, of: 5, losing: [4])
        bench.whole(3, of: 3)
        XCTAssertEqual(bench.asked, [range(2, 400, VideoRepair.toEnd)])
        bench.send(2, 4, of: 5, again: true)
        XCTAssertEqual(bench.events, ["picture 1", "picture 2", "picture 3"])
    }

    /// Pictures of which nothing came at all: typing is a datagram each.
    func testPicturesLostWholeAreAskedFor() {
        let bench = Bench()
        bench.whole(1, idr: true)
        bench.send(2, 0, of: 1, lost: true)
        bench.send(3, 0, of: 1, lost: true)
        bench.whole(4)
        bench.quiet(5)
        XCTAssertEqual(bench.asked, [range(2, 0, VideoRepair.toEnd), range(3, 0, VideoRepair.toEnd)])
        bench.send(3, 0, of: 1, again: true)
        bench.send(2, 0, of: 1, again: true)
        XCTAssertEqual(bench.events, ["picture 1", "picture 2", "picture 3", "picture 4"])
    }

    /// The link gone for a while is not datagrams lost: a keyframe is smaller
    /// than all that was missed.
    func testManyPicturesLostWholeAreGivenUpAtOnce() {
        let bench = Bench()
        bench.whole(1, idr: true)
        bench.whole(11)
        XCTAssertEqual(bench.events, ["picture 1"] + (2...10).map { "damaged \($0)" } + ["picture 11"])
        bench.quiet(50)
        XCTAssertEqual(bench.asked, [])
        // And nothing more is asked for before the next keyframe.
        bench.whole(12, of: 6, losing: [1])
        XCTAssertEqual(bench.asked, [])
        bench.whole(13, of: 6, idr: true, losing: [1])
        XCTAssertEqual(bench.asked, [range(13, 100, 200)])
    }

    /// Asked again a round trip and a little later, four times in all, then
    /// given up and reported, which is what asks for a keyframe.
    func testAnUnansweredRequestIsRepeatedAndThenGivenUp() {
        let bench = Bench()
        bench.whole(1, idr: true)
        bench.whole(2, of: 6, losing: [1])
        bench.whole(3)
        XCTAssertEqual(bench.asked.count, 1)
        bench.quiet(35)
        XCTAssertEqual(bench.asked.count, 1)
        bench.quiet(5)
        XCTAssertEqual(bench.asked.count, 2)
        bench.quiet(110)
        XCTAssertEqual(bench.asked.count, 4)
        XCTAssertEqual(bench.events, ["picture 1"])
        bench.quiet(15)
        // Reported before the one that waited is handed on, so that what holds
        // pictures back is already holding.
        XCTAssertEqual(bench.events, ["picture 1", "damaged 2", "picture 3"])
        bench.quiet(500)
        XCTAssertEqual(bench.asked.count, 4)
        // The answer, at last, starts nothing.
        bench.send(2, 1, of: 6, again: true)
        XCTAssertEqual(bench.reassembler.assemblingCount, 0)
    }

    /// Time that passes while datagrams wait in the socket is this side's.
    func testTheClockIsNotReadWithDatagramsStillWaiting() {
        let bench = Bench()
        bench.whole(1, idr: true)
        bench.whole(2, of: 4, losing: [2])
        bench.wait(400)
        bench.reassembler.tick(quiet: false)
        XCTAssertEqual(bench.asked, [])
        XCTAssertEqual(bench.events, ["picture 1"])
    }

    /// A keyframe on a slow link: quiet for long enough to be asked about, and
    /// still arriving. It is not given up while it does.
    func testAKeyframeStillArrivingIsNotGivenUp() {
        let bench = Bench()
        for part in 0..<40 {
            bench.send(1, part, of: 40, idr: true)
            bench.quiet(15)
        }
        XCTAssertEqual(bench.events, ["picture 1"])
        XCTAssertEqual(bench.reassembler.repaired, 0)
    }

    /// Sent again in order, so the rest of a run is not asked for twice while
    /// it is still coming.
    func testARunComingBackIsNotAskedForAgain() {
        let bench = Bench()
        bench.whole(1, idr: true)
        bench.whole(2, of: 12, losing: Set(1...8))
        XCTAssertEqual(bench.asked, [range(2, 100, 900)])
        bench.quiet(35)
        for part in 1...8 {
            bench.send(2, part, of: 12, again: true)
            bench.quiet(5)
        }
        XCTAssertEqual(bench.asked.count, 1)
        XCTAssertEqual(bench.events, ["picture 1", "picture 2"])
    }

    /// A keyframe needs nothing before it, so it waits for nothing, and what
    /// it overtakes is not reported.
    func testAKeyframeEndsTheWait() {
        let bench = Bench()
        bench.whole(1, idr: true)
        bench.whole(2, of: 6, losing: [1])
        bench.whole(3)
        bench.whole(4, of: 2, idr: true)
        bench.whole(5)
        XCTAssertEqual(bench.events, ["picture 1", "picture 4", "picture 5"])
        XCTAssertEqual(bench.reassembler.damaged, 1)
        XCTAssertEqual(bench.reassembler.complete, 4, "picture 3 came, and nobody needed it")
        bench.quiet(300)
        XCTAssertEqual(bench.events.count, 3)
    }

    /// Until a keyframe has begun to come there is nothing worth repairing.
    func testNothingIsAskedForBeforeTheFirstKeyframe() {
        let bench = Bench()
        bench.whole(1, of: 6, losing: [1])
        bench.quiet(50)
        XCTAssertEqual(bench.asked, [])
        XCTAssertEqual(bench.events, ["damaged 1"])
        bench.whole(2, of: 6, idr: true, losing: [0])
        XCTAssertEqual(bench.asked, [range(2, 0, 100)])
    }

    /// The picture after the one given up is the keyframe already on its way:
    /// that one is still repaired.
    func testAKeyframeOnItsWayOutlivesThePictureBeforeIt() {
        let bench = Bench()
        bench.whole(1, idr: true)
        bench.whole(2, of: 6, losing: [1])
        bench.quiet(150)
        bench.whole(3, of: 6, idr: true, losing: [2])
        bench.quiet(15)
        XCTAssertEqual(bench.events, ["picture 1", "damaged 2"])
        bench.whole(4)
        bench.send(3, 2, of: 6, idr: true, again: true)
        XCTAssertEqual(bench.events, ["picture 1", "damaged 2", "picture 3", "picture 4"])
    }

    /// The same datagram twice, whichever way, is one.
    func testDuplicatesChangeNothing() {
        let bench = Bench()
        bench.whole(1, idr: true)
        bench.whole(2, of: 6, losing: [1])
        bench.send(2, 1, of: 6, again: true)
        bench.send(2, 1, of: 6, again: true)
        bench.arrive(2, 1, of: 6, counter: 103)
        bench.whole(3)
        XCTAssertEqual(bench.events, ["picture 1", "picture 2", "picture 3"])
        XCTAssertEqual(bench.reassembler.repaired, 1)
    }

    /// Many pictures waiting on one is bounded by number as well as by time.
    func testOnlySoManyPicturesWait() {
        let bench = Bench()
        bench.whole(1, idr: true)
        bench.whole(2, of: 6, losing: [1])
        for frameId in UInt32(3)...UInt32(3 + VideoReassembler.maxWaiting) { bench.whole(frameId) }
        XCTAssertEqual(bench.events.prefix(3), ["picture 1", "damaged 2", "picture 3"])
        XCTAssertEqual(bench.events.count, 3 + VideoReassembler.maxWaiting)
    }

    /// With a host that does not send again, all is as it was: nothing is
    /// asked, nothing waits.
    func testWithAnOlderHostNothingIsAskedAndNothingWaits() {
        let bench = Bench(repairs: false)
        bench.whole(1, idr: true)
        bench.whole(2, of: 6, losing: [1])
        XCTAssertFalse(bench.reassembler.needsClock)
        bench.whole(3)
        XCTAssertEqual(bench.events, ["picture 1", "damaged 2", "picture 3"])
        bench.whole(4, of: 6, losing: [5])
        bench.quiet(20)
        XCTAssertEqual(bench.events.count, 3)
        bench.quiet(10)
        XCTAssertEqual(bench.events.last, "damaged 4")
        XCTAssertEqual(bench.asked, [])
        XCTAssertEqual(bench.reassembler.asked, 0)
    }
}
