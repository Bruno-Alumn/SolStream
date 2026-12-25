import XCTest
@testable import MediaSession

/// What of the unacknowledged input outlives the moment MediaClient stops
/// repeating a host that is not answering, and newer input pushing it out of
/// every datagram: how each key and button now stands, so a key let go of
/// during a Wi-Fi roam is not left held on the PC, nor a drag never started.
final class InputGiveUpTests: XCTestCase {
    private let wDown = SMTInput.scanKey(code: 0x11, pressed: true, modifiers: [])
    private let wUp = SMTInput.scanKey(code: 0x11, pressed: false, modifiers: [])
    private let aDown = SMTInput.key(code: 0x41, pressed: true, modifiers: [])
    private let aUp = SMTInput.key(code: 0x41, pressed: false, modifiers: [])
    private let leftDown = SMTInput.mouseButton(.left, pressed: true)
    private let leftUp = SMTInput.mouseButton(.left, pressed: false)
    private let move = SMTInput.mouseMoveRelative(deltaX: 3, deltaY: 1)

    private func point(_ x: Int) -> Data {
        SMTInput.mouseMoveAbsolute(x: x, y: 10, referenceWidth: 1000, referenceHeight: 1000)
    }

    private func seqs(_ events: [(seq: UInt32, blob: Data)]) -> [UInt32] { events.map(\.seq) }

    func testWhatAnEventHolds() {
        XCTAssertEqual(SMTInput.holdTarget(of: wDown)?.releases, false)
        XCTAssertEqual(SMTInput.holdTarget(of: wUp)?.releases, true)
        XCTAssertEqual(SMTInput.holdTarget(of: wDown)?.target, SMTInput.holdTarget(of: wUp)?.target)
        XCTAssertEqual(SMTInput.holdTarget(of: leftUp)?.releases, true)
        XCTAssertEqual(SMTInput.holdTarget(of: SMTInput.mouseButton(.extra2, pressed: false))?.releases,
                       true)
        // Different keys, buttons and kinds are different targets.
        XCTAssertNotEqual(SMTInput.holdTarget(of: wUp)?.target, SMTInput.holdTarget(of: aUp)?.target)
        XCTAssertNotEqual(SMTInput.holdTarget(of: leftUp)?.target,
                          SMTInput.holdTarget(of: SMTInput.mouseButton(.right, pressed: false))?.target)
        XCTAssertNotEqual(SMTInput.holdTarget(of: SMTInput.key(code: 0x11, pressed: false, modifiers: []))?
                            .target,
                          SMTInput.holdTarget(of: wUp)?.target)
        // Nothing held by a move, a scroll or text, nor by a malformed event.
        XCTAssertNil(SMTInput.holdTarget(of: move))
        XCTAssertNil(SMTInput.holdTarget(of: SMTInput.scroll(amount: 120)))
        XCTAssertNil(SMTInput.holdTarget(of: SMTInput.text("a")[0]))
        XCTAssertNil(SMTInput.holdTarget(of: Data([SMTInput.Kind.key.rawValue, 2, 0x00, 0x41])))
        XCTAssertNil(SMTInput.holdTarget(of: Data([SMTInput.Kind.button.rawValue, 5, 1, 0])))
        XCTAssertNil(SMTInput.holdTarget(of: Data()))
    }

    /// The last event for each key and button is owed, the press of A still
    /// held as much as the releases; a move, and the presses let go of since,
    /// are not.
    func testTheLastEventForEachKeyAndButtonIsOwed() {
        let events: [(seq: UInt32, blob: Data)] = [
            (1, leftDown), (2, wDown), (3, move), (4, wUp), (5, aDown), (6, leftUp),
        ]
        XCTAssertEqual(seqs(SMTInput.stillOwed(events)), [4, 5, 6])
    }

    /// A release with a newer press of the same key after it is not owed: sent
    /// late, it would let go of a key the hand is holding.
    func testAReleaseSupersededByAPressIsNotKept() {
        let events: [(seq: UInt32, blob: Data)] = [(1, wUp), (2, wDown)]
        XCTAssertEqual(seqs(SMTInput.stillOwed(events)), [2])
        let again: [(seq: UInt32, blob: Data)] = [(1, wUp), (2, wDown), (3, wUp)]
        XCTAssertEqual(seqs(SMTInput.stillOwed(again)), [3])
    }

    /// With a button goes the place the pointer was sent to last before it,
    /// and only that one. A key acts where the keyboard is, and takes none.
    func testAButtonTakesThePointersPlaceWithIt() {
        let events: [(seq: UInt32, blob: Data)] = [
            (1, point(1)), (2, point(2)), (3, leftDown), (4, point(3)), (5, point(4)), (6, wDown),
        ]
        XCTAssertEqual(seqs(SMTInput.stillOwed(events)), [2, 3, 6])
        XCTAssertEqual(seqs(SMTInput.stillOwed(events + [(7, leftUp), (8, point(5))])), [5, 6, 7])
        XCTAssertEqual(seqs(SMTInput.saidOnce(events + [(7, leftUp), (8, point(5))])), [2, 3, 5, 6, 7])
        XCTAssertEqual(seqs(SMTInput.stillOwed([(3, leftDown)])), [3], "the host has the place")
    }

    /// Kept, and repeated, for five seconds from when each was first kept,
    /// however often the give-up comes round.
    func testAReleaseIsKeptForFiveSeconds() {
        let pending: [(seq: UInt32, blob: Data)] = [(7, aDown), (8, aUp), (9, move)]
        let start: UInt64 = 1_000_000_000
        var kept = MediaClient.keptPastGivingUp(pending, keptSince: [:], now: start)
        XCTAssertEqual(seqs(kept.events), [8])
        XCTAssertEqual(kept.keptSince, [8: start])

        let later = start + MediaClient.owedNanos - 1
        kept = MediaClient.keptPastGivingUp(kept.events, keptSince: kept.keptSince, now: later)
        XCTAssertEqual(seqs(kept.events), [8], "the stamp moved, so it would be kept for ever")
        XCTAssertEqual(kept.keptSince, [8: start])

        kept = MediaClient.keptPastGivingUp(kept.events, keptSince: kept.keptSince,
                                            now: start + MediaClient.owedNanos)
        XCTAssertTrue(kept.events.isEmpty)
        XCTAssertTrue(kept.keptSince.isEmpty)
    }

    /// A release kept from an earlier give-up and one new to this one each
    /// keep their own time.
    func testEachReleaseKeepsItsOwnTime() {
        let start: UInt64 = 2_000_000_000
        let pending: [(seq: UInt32, blob: Data)] = [(3, wUp), (10, leftUp)]
        let kept = MediaClient.keptPastGivingUp(pending, keptSince: [3: start],
                                                now: start + MediaClient.owedNanos)
        XCTAssertEqual(seqs(kept.events), [10])
        XCTAssertEqual(kept.keptSince, [10: start + MediaClient.owedNanos])
    }

    /// Nothing owed, nothing kept: the give-up empties the tail as it did.
    func testWithNothingOwedNothingIsKept() {
        let pending: [(seq: UInt32, blob: Data)] = [(1, move), (2, SMTInput.text("a")[0])]
        let kept = MediaClient.keptPastGivingUp(pending, keptSince: [:], now: 5)
        XCTAssertTrue(kept.events.isEmpty)
    }

    // MARK: - Every datagram, while input keeps coming

    /// What `sendInput` does with each new event: add it, then carry and keep
    /// what `inputBatch` says. Returns each datagram's sequence numbers.
    private struct Sender {
        var unacked: [(seq: UInt32, blob: Data)] = []
        var keptSince: [UInt32: UInt64] = [:]
        var nextSeq: UInt32 = 1

        mutating func send(_ blob: Data, at now: UInt64) -> [UInt32] {
            unacked.append((nextSeq, blob))
            nextSeq += 1
            let out = MediaClient.inputBatch(unacked, keptSince: keptSince, now: now)
            unacked = out.unacked
            keptSince = out.keptSince
            return out.batch.map(\.seq)
        }
    }

    /// W let go of in a network gap while the mouse goes on moving: W-up is in
    /// every datagram, ahead of the newest eight, and outlives the tail of
    /// thirty-two. It used to be in none after the eighth move.
    func testAReleaseFollowedByFortyMovesIsStillSentAndKept() {
        var sender = Sender()
        let start: UInt64 = 1_000_000_000
        _ = sender.send(wDown, at: start)
        _ = sender.send(wUp, at: start)
        for n in 1...40 {
            let batch = sender.send(move, at: start + UInt64(n) * 10_000_000)
            XCTAssertTrue(batch.contains(2), "W-up was not sent with move \(n)")
            // W-up, then the newest eight, in sequence order; and W-down, for
            // as long as it is in the tail and within its 300 ms.
            let newest = Array((sender.nextSeq > 8 ? sender.nextSeq - 8 : 1) ..< sender.nextSeq)
            let down: [UInt32] = n <= 30 ? [1] : []
            XCTAssertEqual(batch, (down + [2] + newest).reduce(into: []) {
                if !$0.contains($1) { $0.append($1) }
            }, "move \(n)")
        }
        XCTAssertTrue(sender.unacked.contains { $0.seq == 2 }, "W-up was trimmed away")
        XCTAssertFalse(sender.unacked.contains { $0.seq == 1 }, "W-down was kept past the tail")
        XCTAssertEqual(sender.unacked.count, 33, "the tail of thirty-two, and W-up")
        // Its time is when it fell behind the newest eight.
        XCTAssertEqual(sender.keptSince[2], start + 8 * 10_000_000)
    }

    /// For five seconds from then, and no longer: an acknowledgement held back
    /// by an older event the host never got would otherwise have it repeated
    /// for the rest of the session.
    func testAReleaseBehindTheNewestIsCarriedForFiveSeconds() {
        var sender = Sender()
        _ = sender.send(wUp, at: 0)
        for _ in 1...8 { _ = sender.send(move, at: 1) }
        XCTAssertEqual(sender.keptSince[1], 1)
        let justBefore = sender.send(move, at: MediaClient.owedNanos)
        XCTAssertTrue(justBefore.contains(1))
        let after = sender.send(move, at: 1 + MediaClient.owedNanos)
        XCTAssertFalse(after.contains(1), "carried past its five seconds")
        // Still in the tail, so still kept, with its time: not carried again.
        XCTAssertTrue(sender.unacked.contains { $0.seq == 1 })
        XCTAssertEqual(sender.keptSince[1], 1)
        // And let go of when the tail moves on.
        for _ in 1...32 { _ = sender.send(move, at: 2 * MediaClient.owedNanos) }
        XCTAssertFalse(sender.unacked.contains { $0.seq == 1 })
        XCTAssertNil(sender.keptSince[1])
    }

    /// W pressed again since: its old release is owed no longer, and sent late
    /// it would let go of the W now held.
    func testAReleaseSupersededIsNoLongerCarried() {
        var sender = Sender()
        _ = sender.send(wUp, at: 0)
        for _ in 1...10 { _ = sender.send(move, at: 0) }
        XCTAssertTrue(sender.send(move, at: MediaClient.saidNanos).contains(1))
        let batch = sender.send(wDown, at: MediaClient.saidNanos)
        XCTAssertFalse(batch.contains(1))
    }

    /// The button pressed and held while the mouse goes on: a drag. The press
    /// was in none after the eighth move, so a short loss left the PC with a
    /// pointer moving over the text instead of selecting it. With it goes
    /// where it was pressed.
    func testAHeldPressFollowedByFortyMovesIsStillSentAndKept() {
        var sender = Sender()
        _ = sender.send(point(1), at: 0)
        _ = sender.send(point(2), at: 0)
        _ = sender.send(leftDown, at: 0)
        for n in 1...40 {
            let batch = sender.send(point(2 + n), at: UInt64(n) * 10_000_000)
            XCTAssertEqual(batch.filter { $0 <= 3 }, n <= 5 ? [1, 2, 3] : [2, 3], "move \(n)")
        }
        // Let go of: how the button stands now is the release, at its place.
        let batch = sender.send(leftUp, at: 41 * 10_000_000)
        XCTAssertFalse(batch.contains(3))
        for n in 1...20 {
            let after = sender.send(point(50 + n), at: UInt64(41 + n) * 10_000_000)
            XCTAssertTrue(after.contains(43) && after.contains(44), "move \(n)")
        }
    }

    /// A click the mouse moves on from at once: both halves and the place, for
    /// 300 ms. Eight moves used to leave a lone release.
    func testAQuickClickIsCarriedWhole() {
        var sender = Sender()
        for blob in [point(1), leftDown, leftUp] { _ = sender.send(blob, at: 0) }
        for n in 1...12 {
            let batch = sender.send(point(1 + n), at: UInt64(n) * 8_000_000)
            XCTAssertTrue(batch.starts(with: [1, 2, 3]), "move \(n)")
        }
        // Later than that it is not clicked: only that the button is up.
        let late = sender.send(point(20), at: MediaClient.saidNanos + 12 * 8_000_000)
        XCTAssertEqual(late.prefix(3), [1, 3, 9])
    }

    /// Typed text is said once too, and no key press makes up for it.
    func testTextIsCarriedBehindTheNewest() {
        var sender = Sender()
        _ = sender.send(SMTInput.text("é")[0], at: 0)
        for _ in 1...20 { XCTAssertEqual(sender.send(move, at: 1).first, 1) }
        for _ in 1...20 { _ = sender.send(move, at: 1) }
        XCTAssertFalse(sender.unacked.contains { $0.seq == 1 }, "kept past the tail")
    }

    /// More releases owed than the eight newest events: every one is carried.
    func testMoreThanEightReleasesAreAllCarried() {
        let keys: [UInt16] = Array(0x10...0x1B)
        var sender = Sender()
        for key in keys {
            _ = sender.send(SMTInput.scanKey(code: key, pressed: true, modifiers: []), at: 0)
        }
        for key in keys {
            _ = sender.send(SMTInput.scanKey(code: key, pressed: false, modifiers: []), at: 0)
        }
        let releases = Array(UInt32(keys.count + 1)...UInt32(2 * keys.count))
        _ = sender.send(move, at: 0)
        let batch = sender.send(move, at: MediaClient.saidNanos)
        XCTAssertEqual(batch.filter { $0 <= releases.last! }, releases, "a release was left out")
    }

    /// A datagram too big for the link loses its oldest text first, never a
    /// release still owed nor the newest event; a batch over the limit used
    /// to be not sent at all.
    func testABatchIsCutToOneDatagram() {
        let text = SMTInput.text(String(repeating: "a", count: 127))[0]
        XCTAssertEqual(text.count, 256)
        var pending: [(seq: UInt32, blob: Data)] = [(1, wUp)]
        for seq in UInt32(2)...9 { pending.append((seq, text)) }
        let batch = MediaClient.inputBatch(pending, keptSince: [:], now: 0).batch
        let size = 4 + batch.reduce(0) { $0 + 4 + $1.blob.count }
        XCTAssertLessThanOrEqual(size, SMT.maxPlaintext)
        XCTAssertEqual(batch.first?.seq, 1, "the release went")
        XCTAssertEqual(batch.last?.seq, 9, "the newest event went")
        XCTAssertEqual(batch.map(\.seq), batch.map(\.seq).sorted())
        XCTAssertEqual(batch.count, 1 + 5)
    }

    /// A batch says nothing below its first event will come again -- so the
    /// host may count those as done -- only when nothing was cut to fit: one
    /// cut is still eligible, and lies below it.
    func testABatchIsWholeOnlyWhenNothingWasCut() {
        let small: [(seq: UInt32, blob: Data)] = (UInt32(1)...5).map { ($0, wUp) }
        XCTAssertTrue(MediaClient.inputBatch(small, keptSince: [:], now: 0).whole)
        let text = SMTInput.text(String(repeating: "a", count: 127))[0]
        var big: [(seq: UInt32, blob: Data)] = [(1, wUp)]
        for seq in UInt32(2)...9 { big.append((seq, text)) }
        XCTAssertFalse(MediaClient.inputBatch(big, keptSince: [:], now: 0).whole)
        // The repeat timer says the same of what it sends, and nothing when
        // it sends nothing.
        let step = MediaClient.repeatStep(small, inputAck: 0, sinceSentMs: 0, keptSince: [:],
                                          tick: 1, now: 0)
        XCTAssertTrue(step.whole)
        let quiet = MediaClient.repeatStep(small, inputAck: 0, sinceSentMs: 301, keptSince: [:],
                                           tick: 1, now: 0)
        XCTAssertTrue(quiet.repeats.isEmpty)
        XCTAssertFalse(quiet.whole)
    }

    // MARK: - The timer

    /// What the timer does over `ticks`, `sinceSentMs` after the last new
    /// event, starting from `unacked`.
    private func run(_ unacked: [(seq: UInt32, blob: Data)], ticks: ClosedRange<Int>,
                     sinceSentMs: Double, now: UInt64 = 0)
        -> (unacked: [(seq: UInt32, blob: Data)], sentOn: [Int: [UInt32]]) {
        var tail = unacked
        var keptSince: [UInt32: UInt64] = [:]
        var sentOn: [Int: [UInt32]] = [:]
        for tick in ticks {
            let step = MediaClient.repeatStep(tail, inputAck: 0, sinceSentMs: sinceSentMs,
                                              keptSince: keptSince, tick: tick, now: now)
            tail = step.unacked
            keptSince = step.keptSince
            if !step.repeats.isEmpty { sentOn[tick] = step.repeats.map(\.seq) }
        }
        return (tail, sentOn)
    }

    /// Within 300 ms of new input, the datagram it went in is sent again on
    /// every tick.
    func testTheTimerRepeatsEveryTickWhileInputIsFresh() {
        let pending: [(seq: UInt32, blob: Data)] = [(7, aDown), (8, aUp), (9, move)]
        let result = run(pending, ticks: 1...20, sinceSentMs: 100)
        XCTAssertEqual(result.sentOn.count, 20)
        XCTAssertEqual(result.sentOn[13], [7, 8, 9])
        XCTAssertEqual(result.unacked.map(\.seq), [7, 8, 9])
    }

    /// After the give-up, the release survives and goes every tenth tick; the
    /// press before it and the move are gone.
    func testAReleaseSurvivesTheGiveUpAndRepeatsEveryTenthTick() {
        let pending: [(seq: UInt32, blob: Data)] = [(7, aDown), (8, aUp), (9, move)]
        let result = run(pending, ticks: 1...30, sinceSentMs: 301)
        XCTAssertEqual(result.unacked.map(\.seq), [8], "the release was dropped at the give-up")
        XCTAssertEqual(result.sentOn, [10: [8], 20: [8], 30: [8]])
    }

    /// With nothing owed, the give-up sends nothing more and keeps nothing.
    func testTheGiveUpWithNothingOwedGoesQuiet() {
        let result = run([(1, move), (2, SMTInput.text("a")[0])], ticks: 1...20, sinceSentMs: 301)
        XCTAssertTrue(result.unacked.isEmpty)
        XCTAssertTrue(result.sentOn.isEmpty)
    }

    /// A button still held when the host stops answering is sent on, at the
    /// place it was pressed: a drag begun in a Wi-Fi roam.
    func testAHeldPressSurvivesTheGiveUp() {
        let result = run([(1, point(1)), (2, leftDown), (3, point(2))], ticks: 1...10, sinceSentMs: 301)
        XCTAssertEqual(result.sentOn, [10: [1, 2]])
    }

    /// Every release kept past the give-up is sent, not the newest eight of
    /// them.
    func testEveryKeptReleaseIsRepeatedNotJustEight() {
        let keys: [UInt16] = Array(0x10...0x1B)
        let pending = keys.enumerated().map { index, key in
            (seq: UInt32(index + 1), blob: SMTInput.scanKey(code: key, pressed: false, modifiers: []))
        }
        let result = run(pending, ticks: 1...10, sinceSentMs: 301)
        XCTAssertEqual(result.sentOn[10], Array(1...UInt32(keys.count)))
    }

    /// And not after five seconds.
    func testKeptReleasesStopAfterFiveSeconds() {
        let start: UInt64 = 1_000_000_000
        var step = MediaClient.repeatStep([(8, aUp)], inputAck: 0, sinceSentMs: 301, keptSince: [:],
                                          tick: 10, now: start)
        XCTAssertEqual(step.repeats.map(\.seq), [8])
        step = MediaClient.repeatStep(step.unacked, inputAck: 0, sinceSentMs: 301,
                                      keptSince: step.keptSince, tick: 20,
                                      now: start + MediaClient.owedNanos)
        XCTAssertTrue(step.unacked.isEmpty)
        XCTAssertTrue(step.repeats.isEmpty)
    }

    /// What the host has acknowledged is neither kept nor sent.
    func testTheTimerSkipsWhatTheHostHas() {
        let step = MediaClient.repeatStep([(7, aDown), (8, aUp)], inputAck: 7, sinceSentMs: 0,
                                          keptSince: [:], tick: 1, now: 0)
        XCTAssertEqual(step.repeats.map(\.seq), [8])
    }
}
