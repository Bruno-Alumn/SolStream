import XCTest
@testable import MediaSession

/// A minute of the stream measured on 2026-12-24 -- 39 pictures a second, about
/// 5 Mbit/s, a 30 ms round trip -- over a link that loses, reorders and
/// repeats datagrams, with and without asking for what was lost.
///
/// The Mac's half is the real one: the reassembler and the hold, driven as
/// MediaClient drives them. The host's is a model of session.cpp's sender,
/// pacer and keyframe limit and of video_resend.h, whose own tests are in
/// updater_tests.cpp. Time is simulated and the dice are seeded, so every run
/// is the same run.
final class VideoLossSimulationTests: XCTestCase {

    struct Outcome {
        var sent = 0
        var damaged = 0
        var repaired = 0
        var decoded = 0
        var keyframeRequests = 0
        var keyframesSent = 0
        var datagrams = 0
        var resent = 0
        /// Milliseconds for which the picture stood still for more than 100.
        var frozenMs = 0.0
        /// When each picture reached the decoder, by frame id.
        var decodedAt: [UInt32: Double] = [:]

        var damagedPercent: Double { 100 * Double(damaged) / Double(max(sent, 1)) }
    }

    private struct Dice {
        var state: UInt64
        mutating func roll() -> Double {   // splitmix64
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
        }
    }

    /// What is due to happen, by time and then in the order it was arranged.
    private struct Agenda {
        private var heap: [(at: Double, order: Int, run: () -> Void)] = []
        private var arranged = 0

        mutating func add(_ at: Double, _ run: @escaping () -> Void) {
            arranged += 1
            heap.append((at, arranged, run))
            var child = heap.count - 1
            while child > 0, before(child, (child - 1) / 2) {
                heap.swapAt(child, (child - 1) / 2)
                child = (child - 1) / 2
            }
        }

        private func before(_ a: Int, _ b: Int) -> Bool {
            (heap[a].at, heap[a].order) < (heap[b].at, heap[b].order)
        }

        mutating func next() -> (at: Double, run: () -> Void)? {
            guard let first = heap.first, let last = heap.popLast() else { return nil }
            if !heap.isEmpty {
                heap[0] = last
                var parent = 0
                while true {
                    var least = parent
                    for child in [parent * 2 + 1, parent * 2 + 2]
                    where child < heap.count && before(child, least) { least = child }
                    if least == parent { break }
                    heap.swapAt(parent, least)
                    parent = least
                }
            }
            return (first.at, first.run)
        }
    }

    private final class Run {
        static let payload = 1212
        static let bitrate = 12_000_000.0   // Automatic, over Tailscale
        static let oneWayMs = 15.0

        struct Sent {
            let bytes: Int
            let isIdr: Bool
            var sent = 0
            var resent = 0
            var at: Double
        }

        let loss: Double
        /// How many datagrams in a row are lost together, on average.
        let burst: Double
        let disorder: Bool
        let repairs: Bool
        var outcome = Outcome()

        private var now = 0.0
        private var agenda = Agenda()
        // Its own dice for each thing decided, so that asking for more does
        // not change which of the first datagrams are lost.
        private var encoderDice = Dice(state: 1), linkDice = Dice(state: 2), backDice = Dice(state: 3)
        private var losingNow = false

        // The host.
        private var nextFrame: UInt32 = 1
        private var wantsIdr = true
        /// The session's first keyframe counts against the limit, as the one the
        /// host asks itself for on first contact does.
        private var lastIdrAt = 0.0
        private var queue: [(frameId: UInt32, bytes: Int, isIdr: Bool)] = []
        private var sending: (frameId: UInt32, offset: Int)?
        private var kept: [UInt32: Sent] = [:]
        private var owed: [VideoRange] = []
        private var nextSlot = 0.0
        private var senderBusy = false
        private var turnForResend = true
        private var allowance = bitrate / 64
        private var refilledAt = 0.0
        private var counter: UInt64 = 0

        // The Mac.
        private let reassembler: VideoReassembler
        private var hold = KeyframeHold()
        private var needKeyframe = false
        private var lastTickAt = 0.0
        private var lastDecodeAt = 0.0

        init(loss: Double, burst: Double = 1, disorder: Bool = true, repairs: Bool) {
            self.loss = loss
            self.burst = burst
            self.disorder = disorder
            self.repairs = repairs
            reassembler = VideoReassembler(repairs: repairs)
            reassembler.clock = { [unowned self] in nanos }
            reassembler.onPicture = { [unowned self] picture in
                XCTAssertEqual(picture.bytes, Self.bytes(picture.frameId, picture.bytes.count))
                switch hold.picture(frameId: picture.frameId, isIdr: picture.isIdr, now: nanos) {
                case .decode: decode(picture.frameId)
                case .holdAndAsk: needKeyframe = true; feedback()
                case .hold, .ignore: break
                }
            }
            reassembler.onDamaged = { [unowned self] frameId in
                if hold.damaged(frameId: frameId, now: nanos) == .holdAndAsk {
                    needKeyframe = true
                    feedback()
                }
            }
            reassembler.onIdrFragment = { [unowned self] in hold.idrArriving(frameId: $0, now: nanos) }
            reassembler.onMissing = { [unowned self] ranges in
                for request in VideoRepair.requests(ranges) {
                    toHost { [unowned self] in take(request) }
                }
            }
        }

        private var nanos: UInt64 { 1_000_000_000 + UInt64(now * 1e6) }

        static func bytes(_ frameId: UInt32, _ count: Int) -> Data {
            var data = Data(repeating: UInt8(frameId % 199) + 1, count: count)
            for (part, at) in stride(from: 0, to: count, by: payload).enumerated() {
                data[at] = UInt8(part % 199) + 1
            }
            return data
        }

        func run(seconds: Double) -> Outcome {
            let end = seconds * 1000
            capture()
            clientTimer()
            // The opening request and the first pong.
            if hold.reaskDue(now: nanos, roundTrip: .unmeasured) { needKeyframe = true; feedback() }
            agenda.add(2 * Self.oneWayMs) { [unowned self] in
                reassembler.roundTripMs = 2 * Self.oneWayMs
            }
            while let next = agenda.next(), next.at < end {
                now = next.at
                next.run()
            }
            shown(at: end)
            outcome.damaged = Int(reassembler.damaged)
            outcome.repaired = Int(reassembler.repaired)
            return outcome
        }

        // MARK: The host

        private func capture() {
            // Moving pictures of 4 to 24 KB; a keyframe of about 130.
            let size = 4_000 + Int(encoderDice.roll() * 20_000)
            let isIdr = wantsIdr
            wantsIdr = false
            queue.append((nextFrame, isIdr ? 120_000 + size : size, isIdr))
            outcome.sent += 1
            if isIdr { outcome.keyframesSent += 1 }
            nextFrame += 1
            wakeSender()
            agenda.add(now + 1000 / 39) { [unowned self] in capture() }
        }

        private func wakeSender() {
            guard !senderBusy else { return }
            senderBusy = true
            nextSlot = max(nextSlot, now)
            agenda.add(nextSlot) { [unowned self] in slot() }
        }

        /// One datagram: owed and new in turn, as SendPicture has it.
        private func slot() {
            if sending == nil, !queue.isEmpty {
                let picture = queue.removeFirst()
                kept[picture.frameId] = Sent(bytes: picture.bytes, isIdr: picture.isIdr, at: now)
                kept = kept.filter { now - $0.value.at <= 1000 }
                sending = (picture.frameId, 0)
            }
            let resend = turnForResend || sending == nil ? nextResend() : nil
            turnForResend = resend == nil
            if let resend {
                put(resend.frameId, resend.start, resend.end, again: true)
                outcome.resent += 1
            } else if let (frameId, offset) = sending, let picture = kept[frameId] {
                let end = min(offset + Self.payload, picture.bytes)
                put(frameId, offset, end, again: false)
                kept[frameId]?.sent = end
                kept[frameId]?.at = now
                sending = end < picture.bytes ? (frameId, end) : nil
            } else {
                senderBusy = false
                return
            }
            agenda.add(max(now, nextSlot)) { [unowned self] in slot() }
        }

        private func nextResend() -> VideoRange? {
            while let range = owed.first {
                guard let picture = kept[range.frameId], now - picture.at <= 1000,
                      range.start < min(range.end, picture.sent) else {
                    owed.removeFirst()
                    continue
                }
                let end = min(range.start + Self.payload, range.end, picture.sent)
                let share = Self.bitrate / 4 / 8000
                allowance = min(Self.bitrate / 64, allowance + (now - refilledAt) * share)
                refilledAt = now
                let cost = Double(end - range.start + 68)
                guard picture.resent + end - range.start <= max(picture.bytes, 4 * Self.payload),
                      allowance >= cost else {
                    owed.removeFirst()
                    continue
                }
                allowance -= cost
                kept[range.frameId]?.resent += end - range.start
                owed[0].start = end
                return VideoRange(frameId: range.frameId, start: range.start, end: end)
            }
            return nil
        }

        private func put(_ frameId: UInt32, _ start: Int, _ end: Int, again: Bool) {
            guard let picture = kept[frameId] else { return }
            counter += 1
            outcome.datagrams += 1
            nextSlot = max(nextSlot, now) + Double(end - start + 68) * 8 / (2 * Self.bitrate) * 1000
            // Lost in runs of `burst` on average, `loss` of them in all.
            let roll = linkDice.roll()
            losingNow = losingNow ? roll < 1 - 1 / burst
                                  : roll < loss / burst / max(1 - loss, 0.01) * (burst > 1 ? 1 : 1 - loss)
            let extra = linkDice.roll(), twice = linkDice.roll()
            if losingNow {
                if burst == 1 { losingNow = false }
                return
            }

            var flags: UInt8 = again ? SMT.flagResent : 0
            if start == 0 { flags |= SMT.flagFrameStart }
            if end == picture.bytes { flags |= SMT.flagFrameEnd }
            if picture.isIdr { flags |= SMT.flagIdr }
            var packet = Data([SMT.typeVideo, flags, 0xF0, 0])
            packet.append(SMTPacket.be(UInt64(frameId), 4))
            packet.append(SMTPacket.be(UInt64(start), 3))
            packet.append(contentsOf: [0, 0, 0, 0, 0])
            var body = Data(repeating: UInt8(frameId % 199) + 1, count: end - start)
            body[0] = UInt8(start / Self.payload % 199) + 1
            packet.append(body)
            let sealedAs = counter
            // One in a hundred overtaken by up to three milliseconds of what
            // follows it, and one in a hundred arriving twice. The replay
            // window turns the second away before it gets this far; here the
            // reassembler has to put up with it.
            let late = disorder && extra < 0.01 ? extra * 300 : 0
            agenda.add(now + Self.oneWayMs + late) { [unowned self] in receive(packet, sealedAs) }
            if disorder && twice < 0.01 {
                agenda.add(now + Self.oneWayMs + 1) { [unowned self] in receive(packet, sealedAs) }
            }
        }

        private func toHost(_ arrives: @escaping () -> Void) {
            guard backDice.roll() >= loss else { return }
            agenda.add(now + Self.oneWayMs, arrives)
        }

        private func take(_ request: Data) {
            for index in 0..<Int(request[1]) {
                let at = 4 + index * 10
                let bytes = [UInt8](request)
                owed.append(VideoRange(frameId: UInt32(SMTPacket.readBE(bytes[at..<at + 4])),
                                       start: Int(SMTPacket.readBE(bytes[at + 4..<at + 7])),
                                       end: Int(SMTPacket.readBE(bytes[at + 7..<at + 10]))))
            }
            wakeSender()
        }

        // MARK: The Mac

        private func feedback() {
            guard needKeyframe else { return }
            needKeyframe = false
            outcome.keyframeRequests += 1
            toHost { [unowned self] in
                guard now - lastIdrAt > KeyframeHold.hostLimitMs else { return }
                lastIdrAt = now
                wantsIdr = true
            }
        }

        private func receive(_ packet: Data, _ counter: UInt64) {
            reassembler.ingest(packet, counter: counter)
            if now - lastTickAt >= (reassembler.needsClock ? 5 : 25) { tick() }
        }

        private func tick() {
            lastTickAt = now
            reassembler.tick()
        }

        private func clientTimer() {
            if reassembler.needsClock ? now - lastTickAt >= 5 : now - lastTickAt >= 200 { tick() }
            if Int(now / 5) % 2 == 0,
               hold.reaskDue(now: nanos, roundTrip: .measured(2 * Self.oneWayMs)) {
                needKeyframe = true
            }
            if Int(now / 5) % 10 == 0 { feedback() }
            agenda.add(now + 5) { [unowned self] in clientTimer() }
        }

        private func shown(at time: Double) {
            if time - lastDecodeAt > 100 { outcome.frozenMs += time - lastDecodeAt }
            lastDecodeAt = time
        }

        private func decode(_ frameId: UInt32) {
            outcome.decoded += 1
            outcome.decodedAt[frameId] = now
            shown(at: now)
        }
    }

    private func compare(_ loss: Double, burst: Double = 1) -> (without: Outcome, with: Outcome) {
        let without = Run(loss: loss, burst: burst, repairs: false).run(seconds: 60)
        let with = Run(loss: loss, burst: burst, repairs: true).run(seconds: 60)
        for (name, o) in [("without", without), ("with   ", with)] {
            print(String(format: "[loss %4.1f%% in runs of %.0f, %@] damaged %4.1f%% (%d of %d), repaired %d, "
                         + "keyframe requests %d, keyframes %d, decoded %d, still for %.1f s, "
                         + "resent %d of %d datagrams",
                         loss * 100, burst, name, o.damagedPercent, o.damaged, o.sent, o.repaired,
                         o.keyframeRequests, o.keyframesSent, o.decoded, o.frozenMs / 1000,
                         o.resent, o.datagrams))
        }
        return (without, with)
    }

    /// The loss the damage measured on 2026-12-24 works out to.
    func testOnePercent() {
        let (without, with) = compare(0.01)
        XCTAssertGreaterThan(without.damagedPercent, 8, "the link as it was measured")
        XCTAssertLessThan(with.damagedPercent, 0.2)
        XCTAssertEqual(with.keyframeRequests, 1, "the opening one")
        XCTAssertGreaterThan(Double(with.decoded), 0.99 * Double(with.sent))
    }

    func testFivePercent() {
        let (without, with) = compare(0.05)
        XCTAssertLessThan(with.damagedPercent, 2)
        XCTAssertLessThan(with.keyframeRequests * 10, without.keyframeRequests)
        XCTAssertLessThan(with.frozenMs, without.frozenMs / 4)
    }

    func testFifteenPercent() {
        let (without, with) = compare(0.15)
        XCTAssertLessThan(with.damagedPercent, without.damagedPercent / 2)
        XCTAssertLessThan(with.keyframeRequests, without.keyframeRequests)
        XCTAssertGreaterThan(with.decoded, without.decoded)
    }

    /// The same one in a hundred, lost four at a time.
    func testOnePercentInRuns() {
        let (without, with) = compare(0.01, burst: 4)
        XCTAssertLessThan(with.damaged * 10, without.damaged)
        XCTAssertLessThan(with.keyframeRequests * 5, without.keyframeRequests)
    }

    /// Nothing lost: every picture reaches the decoder at the very instant it
    /// did before, and nothing is asked for.
    func testNothingLostNothingDelayed() {
        let without = Run(loss: 0, disorder: false, repairs: false).run(seconds: 20)
        let with = Run(loss: 0, disorder: false, repairs: true).run(seconds: 20)
        XCTAssertEqual(with.decodedAt, without.decodedAt)
        XCTAssertGreaterThan(with.decoded, 750)
        XCTAssertEqual(with.resent, 0)
        XCTAssertEqual(with.damaged, 0)
        XCTAssertEqual(with.keyframeRequests, 1)
    }
}
