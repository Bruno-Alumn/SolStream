import XCTest
@testable import AudioRenderer

/// Checks the audio ring buffer's two invariants: latency stays bounded, and the
/// stereo interleave never shifts.
///
/// Both failures are the kind a user reports as something else entirely — "the
/// sound lags further behind the further into a session I get", or "the audio is
/// coming out of the wrong speaker" — with nothing in a log to connect them back
/// to a buffer.
final class AudioRingBufferTests: XCTestCase {

    /// Left channel positive, right channel negative, so a swapped interleave is
    /// visible in the sign of every sample.
    private func stereo(frames: Int, startingAt first: Int = 0) -> [Int16] {
        var samples: [Int16] = []
        for frame in 0..<frames {
            let value = Int16((first + frame) % 1000 + 1)
            samples.append(value)    // left
            samples.append(-value)   // right
        }
        return samples
    }

    private func write(_ samples: [Int16], to ring: AudioRingBuffer) {
        samples.withUnsafeBufferPointer { ring.write($0) }
    }

    private func read(_ count: Int, from ring: AudioRingBuffer) -> [Int16] {
        var out = [Int16](repeating: 0, count: count)
        out.withUnsafeMutableBufferPointer { ring.read(into: $0.baseAddress!, count: count) }
        return out
    }

    /// The output takes 300 ms to start after a rest: the sound that gathers
    /// meanwhile is heard from its beginning, and caught up with in time.
    func testASoundThatStartsTheOutputIsKeptWhole() {
        let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
        write([Int16](repeating: 0, count: 2400), to: ring)
        ring.startOver()
        XCTAssertFalse(ring.wasPlayed(within: 60))
        var written: [Int16] = []
        for packet in 0..<60 {
            let samples = stereo(frames: 240, startingAt: packet * 240)
            write(samples, to: ring)
            written += samples
        }
        XCTAssertEqual(read(960, from: ring), Array(written[..<960]), "the beginning was cut")
        XCTAssertEqual(ring.framesDropped, 0)
        // As fast as it comes from here on, a little less is left each time,
        // never a jump.
        for packet in 60..<800 {
            let before = ring.available
            write(stereo(frames: 240, startingAt: packet * 240), to: ring)
            XCTAssertLessThanOrEqual(before + 480 - ring.available, 192)
            _ = read(480, from: ring)
        }
        XCTAssertLessThanOrEqual(ring.available, 50 * 96)
    }

    /// A headset can take a second or more.
    func testASoundThatStartsASlowOutputIsKeptWhole() {
        let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
        ring.startOver()
        XCTAssertTrue(ring.awaitsSound)
        XCTAssertFalse(ring.wasAsked)
        XCTAssertEqual(read(960, from: ring), [Int16](repeating: 0, count: 960))
        XCTAssertTrue(ring.wasAsked, "it is alive, with nothing to play yet")
        XCTAssertFalse(ring.wasPlayed(within: 60))
        XCTAssertTrue(ring.wasAsked(within: 60), "which is what a stall is told by")
        let written = stereo(frames: 72_000)
        for packet in 0..<300 {
            write(Array(written[(packet * 480)..<((packet + 1) * 480)]), to: ring)
        }
        XCTAssertFalse(ring.awaitsSound)
        XCTAssertEqual(read(960, from: ring), Array(written[..<960]), "the beginning was cut")
        XCTAssertEqual(ring.framesDropped, 0)
        ring.startOver()
        XCTAssertFalse(ring.wasAsked, "asked before the rest, which says nothing")
        XCTAssertFalse(ring.wasAsked(within: 60))
    }

    /// Caught up with in the same time whatever the packets' length: it was
    /// two milliseconds of each, twenty seconds of lag with the longest.
    func testASlowStartIsCaughtUpWithInFiveSecondsWhateverThePackets() {
        for milliseconds in [5, 10, 20] {
            let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
            ring.startOver()
            let frames = 48 * milliseconds
            for packet in 0..<(1900 / milliseconds) {
                write(stereo(frames: frames, startingAt: packet * frames), to: ring)
            }
            for packet in 0..<(5000 / milliseconds) {
                _ = read(frames * 2, from: ring)
                write(stereo(frames: frames, startingAt: packet * frames), to: ring)
            }
            XCTAssertLessThanOrEqual(ring.available, 120 * 96, "\(milliseconds) ms packets")
        }
    }

    func testRoundTripsExactly() {
        let ring = AudioRingBuffer(prefillMilliseconds: 0)
        let input = stereo(frames: 240)
        write(input, to: ring)
        XCTAssertEqual(ring.available, input.count)
        XCTAssertEqual(read(input.count, from: ring), input)
        XCTAssertEqual(ring.available, 0)
    }

    /// Repeated writes and reads have to keep working once the indices wrap past
    /// the end of the storage.
    func testSurvivesWraparound() {
        let ring = AudioRingBuffer(capacityMilliseconds: 20, targetMilliseconds: 5,
                                   ceilingMilliseconds: 15, prefillMilliseconds: 0)
        for round in 0..<50 {
            let input = stereo(frames: 96, startingAt: round * 96)
            write(input, to: ring)
            XCTAssertEqual(read(input.count, from: ring), input,
                           "round \(round) came back different")
        }
    }

    func testUnderrunPadsWithSilence() {
        let ring = AudioRingBuffer(prefillMilliseconds: 0)
        write(stereo(frames: 2), to: ring)
        let out = read(400, from: ring)
        XCTAssertEqual(Array(out.prefix(4)), stereo(frames: 2))
        // Past the 2 ms the end is faded over.
        XCTAssertEqual(Array(out.dropFirst(4 + 192)), [Int16](repeating: 0, count: 204))
        XCTAssertEqual(read(400, from: ring), [Int16](repeating: 0, count: 400), "faded twice")
    }

    /// The largest change from one sample to the next, on either side.
    private func worstStep(_ samples: [Int16]) -> Int {
        (2..<samples.count).map { abs(Int(samples[$0]) - Int(samples[$0 - 2])) }.max() ?? 0
    }

    /// 440 Hz, whose own steepest step is 461, from `frame` on.
    private func tone(frames: Int, from frame: Int) -> [Int16] {
        (frame..<(frame + frames)).flatMap { at -> [Int16] in
            let value = Int16(8000 * sin(2 * Double.pi * 440 * Double(at) / 48000))
            return [value, -value]
        }
    }

    /// Run dry in the middle of a tone, at any point in it and however much
    /// the device asks for at a time, and then go on: no jump at either end.
    func testRunningDryDoesNotClick() {
        for read in [128, 480, 1024] {
            for cut in stride(from: 0, to: 110, by: 9) {
                let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
                let first = 48 * 30 + cut
                write(tone(frames: first, from: 0), to: ring)
                var heard: [Int16] = []
                while ring.available > 0 { heard += self.read(read, from: ring) }
                for _ in 0..<4 { heard += self.read(read, from: ring) }
                XCTAssertEqual(heard.suffix(2), [0, 0])
                write(tone(frames: 48 * 30, from: first + 700), to: ring)
                for _ in 0..<3 { heard += self.read(read, from: ring) }
                XCTAssertLessThan(worstStep(heard), 700, "reads of \(read), cut at \(cut)")
                XCTAssertGreaterThan(heard.suffix(480).max() ?? 0, 7000, "never came back")
            }
        }
    }

    /// A sound that ended is no sound broken off: the next begins as sharply
    /// as it was made.
    func testASoundAfterSilenceIsNotFadedIn() {
        let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
        write(tone(frames: 48 * 30, from: 0) + [Int16](repeating: 0, count: 1920), to: ring)
        while ring.available > 0 { _ = read(480, from: ring) }
        _ = read(480, from: ring)
        let sharp = [Int16](repeating: 9000, count: 96 * 30)
        write(sharp, to: ring)
        XCTAssertEqual(read(480, from: ring), Array(sharp.prefix(480)))
    }

    /// Opus leaves a faint trace of a sound that stops short, which looks
    /// like one broken off. What comes after a pause is another sound -- but
    /// not after a loud one cut off, which the network took that long to go
    /// on with: that clicked after every dropout of 100 ms and more.
    func testOnlyASoundBrokenOffIsFadedBackIn() {
        for (trace, pause, fades) in [(40, 20, true), (40, 400, false), (nil, 20, true),
                                      (nil, 400, true)] as [(Int16?, Int, Bool)] {
            let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
            let tick = AudioRingBuffer.idleFlushTicks / 100   // a millisecond
            func read(_ count: Int, at now: UInt64) -> [Int16] {
                var out = [Int16](repeating: 0, count: count)
                out.withUnsafeMutableBufferPointer {
                    ring.read(into: $0.baseAddress!, count: count, now: now)
                }
                return out
            }
            write(tone(frames: 48 * 30, from: 0)
                  + [Int16](repeating: trace ?? 0, count: trace == nil ? 0 : 960), to: ring)
            var now: UInt64 = 1_000 * tick
            while ring.available > 0 { _ = read(960, at: now); now += 10 * tick }
            _ = read(960, at: now)
            now += UInt64(pause) * tick
            let sharp = [Int16](repeating: 9000, count: 96 * 30)
            sharp.withUnsafeBufferPointer { ring.write($0, now: now) }
            XCTAssertEqual(read(480, at: now)[0] < 9000, fades, "\(trace ?? 8000), \(pause) ms")
        }
    }

    /// Quiet when the ring ran dry, and loud by the time the packets come
    /// again: the lost ones say it is one sound, not the pause before another.
    func testALoudReturnAfterLostPacketsDoesNotClick() {
        for level in [0, 400] as [Int16] {
            let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
            write([Int16](repeating: level, count: 96 * 30), to: ring)
            while ring.available > 0 { _ = read(480, from: ring) }
            _ = read(960, from: ring)
            Thread.sleep(forTimeInterval: 0.15)
            AudioRenderer.fill(5760, of: ring, with: nil)
            XCTAssertEqual(ring.available, 0, "heard as silence already")
            write([Int16](repeating: 9000, count: 96 * 30), to: ring)
            let heard = read(480, from: ring)
            XCTAssertLessThan(worstStep([0, 0] + heard), 700, "\(level) before")
            XCTAssertEqual(heard.last, 9000)
        }
    }

    /// A long hole filled while a backlog is still being trimmed, with next to
    /// nothing left waiting: the trim does not take the fade with it.
    func testATrimLeavesTheFadeIntoAHole() {
        for left in [0, 24, 48] {
            let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
            let first = ring.levels.ceiling / 2 + 240 + left
            write(tone(frames: first, from: 0), to: ring)
            var heard = read(480, from: ring)
            heard += read(ring.available - 2 * left, from: ring)
            XCTAssertEqual(ring.available, 2 * left)
            let dropped = ring.framesDropped
            ring.writeSilence(5760)
            XCTAssertGreaterThan(ring.framesDropped, dropped, "nothing was trimmed")
            while ring.available > 0 { heard += read(480, from: ring) }
            XCTAssertGreaterThan(heard.prefix(960).max() ?? 0, 7000, "nothing was played")
            XCTAssertLessThan(worstStep(heard), 700, "\(left) frames waiting")
        }
    }

    /// Started over, nothing of the sound before shapes the next one.
    func testStartingOverForgetsTheFades() {
        let sharp = [Int16](repeating: 9000, count: 96 * 30)
        for state in ["fading out", "broken off", "filled in", "playing"] {
            let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
            write(tone(frames: 48 * 30 + 27, from: 0), to: ring)
            switch state {
            case "fading out": _ = read(ring.available + 20, from: ring)
            case "broken off": _ = read(ring.available + 960, from: ring)
            case "filled in": ring.writeSilence(480)
            default: _ = read(480, from: ring)
            }
            ring.startOver()
            XCTAssertEqual(read(96, from: ring), [Int16](repeating: 0, count: 96), state)
            write(sharp, to: ring)
            XCTAssertEqual(read(480, from: ring), Array(sharp.prefix(480)), state)
        }
    }

    /// A lost packet of lossless sound, filled with silence: faded into and
    /// out of again.
    func testSilenceForLostSoundDoesNotClick() {
        for cut in stride(from: 0, to: 110, by: 9) {
            let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
            write(tone(frames: 1440 + cut, from: 0), to: ring)
            var heard: [Int16] = []
            // Every other time with all of it played, and no more asked for.
            if cut % 2 == 0 {
                heard = read(480, from: ring)
                heard += read(ring.available, from: ring)
            }
            AudioRenderer.fill(480, of: ring, with: nil)
            write(tone(frames: 480, from: 1680 + cut), to: ring)
            while ring.available > 0 { heard += read(480, from: ring) }
            XCTAssertGreaterThan(heard.prefix(960).max() ?? 0, 7000, "nothing was played")
            XCTAssertEqual(heard[2 * (1440 + cut + 120)], 0, "the hole is silent")
            XCTAssertGreaterThan(heard[(2 * (1440 + cut + 340))...].max() ?? 0, 7000)
            XCTAssertLessThan(worstStep(heard), 700, "cut at \(cut)")
        }
    }

    /// The ratchet this replaced: on overrun the old buffer refused the incoming
    /// sample, so the newest audio was thrown away and the backlog stayed at its
    /// maximum forever. Overflow must cost the *oldest* audio.
    func testOverrunDropsOldestNotNewest() {
        let ring = AudioRingBuffer(capacityMilliseconds: 10, targetMilliseconds: 2,
                                   ceilingMilliseconds: 8)
        // 10 ms of capacity is 480 frames at 48 kHz.
        write(stereo(frames: 400, startingAt: 0), to: ring)
        let newest = stereo(frames: 400, startingAt: 400)
        write(newest, to: ring)

        let out = read(ring.available, from: ring)
        XCTAssertGreaterThan(ring.framesDropped, 0)
        // Whatever survived must be a suffix of what went in, i.e. the newest,
        // but for the 2 ms at its start that fade in from what was dropped.
        let kept = out.count - 2 * 96
        XCTAssertGreaterThan(kept, 0)
        XCTAssertEqual(Array(out.suffix(kept)), Array(newest.suffix(kept)))
    }

    /// Latency must be bounded rather than only capped: crossing the ceiling
    /// trims back to the target instead of sitting at capacity forever.
    func testBacklogIsTrimmedTowardsTheTarget() {
        let ring = AudioRingBuffer(capacityMilliseconds: 500, targetMilliseconds: 50,
                                   ceilingMilliseconds: 120)
        // 300 ms of audio in one burst, well past the 120 ms ceiling.
        write(stereo(frames: 48000 * 300 / 1000), to: ring)

        let targetSamples = (48000 * 50 / 1000) * 2
        XCTAssertEqual(ring.available, targetSamples,
                       "backlog should be trimmed to the target, not left at the ceiling")
    }

    /// The channel swap. Every trim must move whole frames, or the L,R parity
    /// shifts for everything afterwards and the speakers stay swapped for the
    /// rest of the session.
    func testInterleaveParitySurvivesTrimming() {
        let ring = AudioRingBuffer(capacityMilliseconds: 10, targetMilliseconds: 2,
                                   ceilingMilliseconds: 8, prefillMilliseconds: 0)
        // Odd frame counts, so a trim that rounded carelessly would land between
        // a left and a right sample.
        for round in 0..<40 {
            write(stereo(frames: 77, startingAt: round * 77), to: ring)
            XCTAssertEqual(ring.available % 2, 0, "backlog split a stereo frame")

            let out = read(ring.available, from: ring)
            for index in stride(from: 0, to: out.count, by: 2) {
                XCTAssertGreaterThan(out[index], 0, "left sample at \(index) is not a left sample")
                XCTAssertLessThan(out[index + 1], 0, "right sample at \(index + 1) is not a right sample")
            }
        }
    }

    /// A packet larger than the whole ring keeps its newest end rather than
    /// being refused outright.
    func testPacketLargerThanCapacityKeepsItsNewestEnd() {
        let ring = AudioRingBuffer(capacityMilliseconds: 10, targetMilliseconds: 2,
                                   ceilingMilliseconds: 200, prefillMilliseconds: 0)
        let capacitySamples = (48000 * 10 / 1000) * 2
        let input = stereo(frames: 2000)   // 4000 samples, well over capacity
        write(input, to: ring)

        XCTAssertEqual(ring.available, capacitySamples)
        XCTAssertEqual(read(capacitySamples, from: ring), Array(input.suffix(capacitySamples)))
    }

    /// Playback waits for a cushion before it starts, and again after it runs
    /// dry, so a sound does not begin from an empty buffer that the next late
    /// packet turns into a click.
    func testPlaybackWaitsForTheCushionAndReprimesAfterAnUnderrun() {
        let ring = AudioRingBuffer(prefillMilliseconds: 25)
        let fiveMs = 48000 * 5 / 1000
        write(stereo(frames: fiveMs), to: ring)
        XCTAssertEqual(read(fiveMs * 2, from: ring), [Int16](repeating: 0, count: fiveMs * 2),
                       "played before the cushion was there")
        XCTAssertEqual(ring.available, fiveMs * 2, "the held audio was consumed")

        write(stereo(frames: fiveMs * 5, startingAt: fiveMs), to: ring)   // now 30 ms
        let out = read(fiveMs * 2, from: ring)
        XCTAssertEqual(out, stereo(frames: fiveMs), "the cushion did not start playing in order")

        // Drain it, run dry, and the next packet has to wait for a cushion again.
        // Past the 2 ms its end is faded over.
        _ = read(ring.available + 194, from: ring)
        write(stereo(frames: fiveMs), to: ring)
        XCTAssertEqual(read(2, from: ring), [0, 0], "did not re-prime after the underrun")
    }

    /// The host sends a sound and then nothing, so one shorter than the
    /// cushion waited in the ring for the next sound and played glued to its
    /// front. Once nothing has arrived for a while it is played as it is.
    func testASoundShorterThanTheCushionIsPlayedOnceNothingMoreComes() {
        let ring = AudioRingBuffer(latency: .init(prefillMilliseconds: 60, targetMilliseconds: 80,
                                                  ceilingMilliseconds: 200))
        let idle = AudioRingBuffer.idleFlushTicks
        XCTAssertGreaterThan(idle, 0)
        let fortyMs = 48000 * 40 / 1000
        let click = stereo(frames: fortyMs)
        let start: UInt64 = 1_000_000
        click.withUnsafeBufferPointer { ring.write($0, now: start) }

        func read(_ count: Int, at now: UInt64) -> [Int16] {
            var out = [Int16](repeating: 0, count: count)
            out.withUnsafeMutableBufferPointer {
                ring.read(into: $0.baseAddress!, count: count, now: now)
            }
            return out
        }

        // Still arriving, for all the ring knows: held for the cushion.
        XCTAssertEqual(read(1024, at: start + idle - 1), [Int16](repeating: 0, count: 1024),
                       "played before the sound could be known to have ended")
        XCTAssertEqual(ring.available, click.count)

        // Nothing more came. Out it goes, in order, over as many reads as it
        // takes, with silence after its end.
        var heard: [Int16] = []
        var now = start + idle
        while heard.count < click.count + 1024 {
            heard += read(1024, at: now)
            now += 1
        }
        XCTAssertEqual(Array(heard[..<click.count]), click)
        // It stops at full strength, so its end is faded over 2 ms.
        XCTAssertEqual(Array(heard[(click.count + 192)...]),
                       [Int16](repeating: 0, count: heard.count - click.count - 192))
        XCTAssertEqual(ring.available, 0)

        // And the next sound waits for its cushion like any other, however
        // long after the last write it is first read.
        let next = stereo(frames: fortyMs, startingAt: 500)
        next.withUnsafeBufferPointer { ring.write($0, now: now + 10 * idle) }
        XCTAssertEqual(read(1024, at: now + 10 * idle + 1), [Int16](repeating: 0, count: 1024),
                       "did not re-prime after the short sound")
        XCTAssertEqual(ring.available, next.count)
    }

    /// A packet that arrives inside the wait starts it again: a sound still
    /// arriving is never played from under its cushion.
    func testAPacketInsideTheWaitKeepsTheSoundHeld() {
        let ring = AudioRingBuffer(latency: .init(prefillMilliseconds: 60, targetMilliseconds: 80,
                                                  ceilingMilliseconds: 200))
        let idle = AudioRingBuffer.idleFlushTicks
        let tenMs = stereo(frames: 480)
        tenMs.withUnsafeBufferPointer { ring.write($0, now: 1000) }
        tenMs.withUnsafeBufferPointer { ring.write($0, now: 1000 + idle - 1) }
        var out = [Int16](repeating: 7, count: 512)
        out.withUnsafeMutableBufferPointer {
            ring.read(into: $0.baseAddress!, count: 512, now: 1000 + idle + 5)
        }
        XCTAssertEqual(out, [Int16](repeating: 0, count: 512))
        XCTAssertEqual(ring.available, tenMs.count * 2)
    }

    /// Ordinary drift comes down a little per packet, not as one jump.
    func testDriftIsTrimmedGently() {
        let ring = AudioRingBuffer(capacityMilliseconds: 500, targetMilliseconds: 50,
                                   ceilingMilliseconds: 120, prefillMilliseconds: 0)
        write(stereo(frames: 48000 * 118 / 1000), to: ring)   // just under the ceiling
        write(stereo(frames: 48000 * 5 / 1000), to: ring)     // crosses it
        let afterMs = Double(ring.available / 2) / 48.0
        XCTAssertGreaterThan(afterMs, 115, "drift was corrected as one jump")
        XCTAssertLessThan(afterMs, 123)
    }

    /// Past the ceiling once, the backlog comes all the way back to the
    /// target while the Mac plays as fast as the PC sends -- it used to stop
    /// a trim under the ceiling and stay there, 120 ms behind the picture.
    func testABacklogIsTrimmedBackToTheTarget() {
        let ring = AudioRingBuffer(capacityMilliseconds: 500, targetMilliseconds: 50,
                                   ceilingMilliseconds: 120, prefillMilliseconds: 0)
        write(stereo(frames: 48000 * 125 / 1000), to: ring)
        for _ in 0..<200 {
            write(stereo(frames: 240), to: ring)
            _ = read(480, from: ring)
        }
        let settledMs = Double(ring.available / 2) / 48.0
        XCTAssertLessThan(settledMs, 55, "the backlog stayed at the ceiling")
        XCTAssertGreaterThanOrEqual(settledMs, 44, "measured after a read, so one packet under the target")
    }

    /// Sound written but never read out -- the device's callback stopped --
    /// was never played.
    func testSoundNotReadOutWasNotPlayed() {
        let ring = AudioRingBuffer(capacityMilliseconds: 500, targetMilliseconds: 50,
                                   ceilingMilliseconds: 120, prefillMilliseconds: 0)
        write(stereo(frames: 480), to: ring)
        XCTAssertFalse(ring.wasPlayed(within: 2))
        _ = read(480, from: ring)
        XCTAssertTrue(ring.wasPlayed(within: 2))
    }

    func testEmptyWriteIsIgnored() {
        let ring = AudioRingBuffer()
        write([], to: ring)
        XCTAssertEqual(ring.available, 0)
    }

    // MARK: - Buffering

    private func samples(ms: Int) -> Int { 48000 * ms / 1000 * 2 }

    func testBufferingChoicesMapToTheirLevels() {
        XCTAssertEqual(AudioRenderer.Buffering.lowLatency.latency,
                       .init(prefillMilliseconds: 25, targetMilliseconds: 50, ceilingMilliseconds: 120,
                             settles: true))
        XCTAssertEqual(AudioRenderer.Buffering.steady.latency,
                       .init(prefillMilliseconds: 60, targetMilliseconds: 100, ceilingMilliseconds: 220))
    }

    func testSwitchingBufferingSwapsAllThreeLevels() {
        let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
        XCTAssertTrue(ring.levels == (samples(ms: 25), samples(ms: 50), samples(ms: 120)))
        ring.setLatency(AudioRenderer.Buffering.steady.latency)
        XCTAssertTrue(ring.levels == (samples(ms: 60), samples(ms: 100), samples(ms: 220)))
        ring.setLatency(AudioRenderer.Buffering.lowLatency.latency)
        XCTAssertTrue(ring.levels == (samples(ms: 25), samples(ms: 50), samples(ms: 120)))
    }

    /// Steady lets a clump of packets stand as cushion that low latency trims.
    func testSteadyKeepsABacklogLowLatencyWouldTrim() {
        let low = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
        write(stereo(frames: 48 * 200), to: low)
        XCTAssertLessThan(low.available, samples(ms: 200))

        let steady = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
        steady.setLatency(AudioRenderer.Buffering.steady.latency)
        write(stereo(frames: 48 * 200), to: steady)
        XCTAssertEqual(steady.available, samples(ms: 200))

        // And a burst past twice the new ceiling goes to the new target.
        write(stereo(frames: 48 * 250), to: steady)
        XCTAssertEqual(steady.available, samples(ms: 100))
    }

    /// `seconds` of sound arriving and played at the same rate, in 5 ms packets
    /// and 10 ms reads, with a clump of `clump` ms late by as much every
    /// `every` seconds. Returns the backlog after each read, in ms.
    private func play(_ ring: AudioRingBuffer, seconds: Int, clump: Int = 0,
                      every: Int = 1) -> [Double] {
        var backlog: [Double] = []
        var late = 0
        for tick in 0..<(seconds * 100) {
            if clump > 0, tick % (every * 100) == 50 { late = clump / 10 }
            if late > 0 {
                late -= 1
                if late == 0 { for _ in 0..<(clump / 5) { write(stereo(frames: 240), to: ring) } }
            } else {
                for _ in 0..<2 { write(stereo(frames: 240), to: ring) }
            }
            _ = read(960, from: ring)
            backlog.append(Double(ring.available / 2) / 48)
        }
        return backlog
    }

    /// A late clump that leaves the backlog between the target and the ceiling
    /// is given back at low latency once it has gone unused, and kept at
    /// steady, where it is the cushion for the next gap.
    func testABacklogNobodyNeededIsGivenBackAtLowLatency() {
        for buffering in AudioRenderer.Buffering.allCases {
            let ring = AudioRingBuffer(latency: buffering.latency)
            _ = play(ring, seconds: 1)
            let extra = buffering == .lowLatency ? 70 : 100
            write(stereo(frames: 48 * extra), to: ring)
            let before = play(ring, seconds: 5)
            XCTAssertGreaterThan(before.last!, Double(extra), "given back before it was known unused")
            let after = play(ring, seconds: 20).last!
            if buffering == .lowLatency {
                XCTAssertLessThanOrEqual(after, 50, "the sound stayed behind the picture")
            } else {
                XCTAssertEqual(after, before.last!, accuracy: 0.1)
            }
        }
    }

    /// A path that goes on clumping uses its backlog, and keeps it.
    func testABacklogThatIsUsedIsKept() {
        let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
        write(stereo(frames: 48 * 90), to: ring)
        _ = play(ring, seconds: 5, clump: 60, every: 2)
        let dropped = ring.framesDropped
        let backlog = play(ring, seconds: 30, clump: 60, every: 2)
        XCTAssertEqual(ring.framesDropped, dropped, "a cushion in use was trimmed")
        XCTAssertGreaterThan(backlog.min()!, 0)
    }

    /// Sound that never stops, played by a clock `fasterBy` parts in a million
    /// faster than the one that made it, each packet up to 8 ms late. Returns
    /// how many reads came up short after the sound had started.
    private func gaps(_ ring: AudioRingBuffer, seconds: Double, fasterBy ppm: Double) -> Int {
        let packet = [Int16](repeating: 1000, count: 480)
        let readEvery = 0.010 * (1 - ppm / 1_000_000)
        var gaps = 0
        var sent = 0
        var arrives = 0.0
        for tick in 1...Int(seconds / readEvery) {
            let now = Double(tick) * readEvery
            while arrives <= now {
                write(packet, to: ring)
                sent += 1
                // In order, as they are played: a late one holds up the next.
                arrives = max(arrives, Double(sent) * 0.005 + Double(sent * 7 % 9) * 0.001)
            }
            let heard = read(960, from: ring)
            if now > 1, heard.contains(0) { gaps += 1 }
        }
        return gaps
    }

    /// The Mac's clock the faster one: the cushion is kept up rather than run
    /// down to a gap every few minutes. Ten times a real clock's error, so that
    /// five minutes are fifty.
    func testAFasterClockDoesNotRunTheCushionDown() {
        for buffering in AudioRenderer.Buffering.allCases {
            let ring = AudioRingBuffer(latency: buffering.latency)
            XCTAssertEqual(gaps(ring, seconds: 300, fasterBy: 500), 0, "\(buffering)")
            XCTAssertGreaterThan(ring.framesAdded, 0)
            // What the clock takes, 24 frames a second, and little more.
            XCTAssertLessThan(ring.framesAdded, 300 * 24 + 48 * 50)
            XCTAssertEqual(ring.framesDropped, 0)
        }
    }

    /// Equal clocks and an even arrival: nothing is added.
    func testNothingIsAddedToSoundThatKeepsUp() {
        for buffering in AudioRenderer.Buffering.allCases {
            let ring = AudioRingBuffer(latency: buffering.latency)
            _ = play(ring, seconds: 20)
            XCTAssertEqual(ring.framesAdded, 0)
        }
    }

    /// The added frame lies between its neighbours, where they differ least,
    /// and everything else is as it arrived, left on the left.
    func testTheAddedFrameIsHeardLeast() {
        let ring = AudioRingBuffer(targetMilliseconds: 50, prefillMilliseconds: 10)
        write(stereo(frames: 480), to: ring)
        _ = read(480 * 2, from: ring)
        XCTAssertEqual(ring.available, 0)
        // Flattest between the third frame and the fourth.
        let packet: [Int16] = [0, 0, 900, -900, 2000, -2000, 2010, -2006, 3000, -3000]
        write(packet, to: ring)
        XCTAssertEqual(ring.framesAdded, 1)
        XCTAssertEqual(read(12, from: ring),
                       [0, 0, 900, -900, 2000, -2000, 2005, -2003, 2010, -2006, 3000, -3000])
    }

    /// Back to low latency on a live stream: the backlog comes down a couple of
    /// milliseconds per packet, not as one audible jump.
    func testSwitchingToLowLatencyTrimsGently() {
        let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.steady.latency)
        write(stereo(frames: 48 * 200), to: ring)
        ring.setLatency(AudioRenderer.Buffering.lowLatency.latency)
        write(stereo(frames: 48 * 5), to: ring)
        XCTAssertEqual(ring.available, samples(ms: 203))
    }

    /// Steady's larger cushion is what playback waits for after it primes.
    func testSteadyWaitsForItsLargerCushion() {
        let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
        ring.setLatency(AudioRenderer.Buffering.steady.latency)
        write(stereo(frames: 48 * 30), to: ring)
        XCTAssertEqual(read(4, from: ring), [0, 0, 0, 0], "played before the steady cushion was there")
        write(stereo(frames: 48 * 35, startingAt: 48 * 30), to: ring)
        XCTAssertEqual(read(4, from: ring), Array(stereo(frames: 2)))
    }

    /// A device that reads more at a time than the cushion holds starts once a
    /// whole read past it has arrived -- and never later than the ceiling,
    /// above which the ring trims itself and the cushion could never be met.
    func testTheCushionAllowsForTheDevicesRead() {
        XCTAssertEqual(AudioRingBuffer.primedAt(prefill: 2400, read: 1024, ceiling: 11520), 2400)
        XCTAssertEqual(AudioRingBuffer.primedAt(prefill: 2400, read: 4096, ceiling: 11520), 6496)
        XCTAssertEqual(AudioRingBuffer.primedAt(prefill: 2400, read: 16384, ceiling: 11520), 11520)
    }

    /// A tone, trimmed a step at a time while it plays, has no jump in it: two
    /// milliseconds cut out as they were left a click with every packet.
    func testTrimmingABacklogDoesNotClick() {
        let ring = AudioRingBuffer(capacityMilliseconds: 500, targetMilliseconds: 50,
                                   ceilingMilliseconds: 120)
        var frame = 0
        func tone(ms: Int) -> [Int16] {
            var samples: [Int16] = []
            for _ in 0..<(48 * ms) {
                let value = Int16(8000 * sin(2 * Double.pi * 440 * Double(frame) / 48000))
                samples += [value, -value]
                frame += 1
            }
            return samples
        }
        write(tone(ms: 115), to: ring)
        var heard: [Int16] = []
        // Two packets now and then before the device reads, as Wi-Fi brings
        // them, so that one trim lands on another.
        for turn in 0..<60 {
            write(tone(ms: 5), to: ring)
            if turn % 3 == 0 { write(tone(ms: 5), to: ring) }
            heard += read(480, from: ring)
            if turn % 3 == 0 { heard += read(480, from: ring) }
        }
        XCTAssertGreaterThan(ring.framesDropped, 48 * 50)
        var worst = 0
        for index in 2..<heard.count {
            worst = max(worst, abs(Int(heard[index]) - Int(heard[index - 2])))
        }
        // The tone's own steepest step is 461.
        XCTAssertLessThan(worst, 700)
    }

    /// Sound lost for longer than the cushion lasts was heard as silence
    /// already: filling it in as well left everything after it late.
    func testSilenceForLostSoundDoesNotLeaveTheRestLate() {
        let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
        write(stereo(frames: 48 * 25), to: ring)
        for _ in 0..<20 {
            write(stereo(frames: 48 * 5), to: ring)
            _ = read(480, from: ring)
        }
        let before = ring.available
        // 100 ms of nothing, and then the packets go on.
        for _ in 0..<20 { _ = read(480, from: ring) }
        XCTAssertEqual(ring.available, 0)
        ring.writeSilence(480 * 12)
        for _ in 0..<20 {
            write(stereo(frames: 48 * 5), to: ring)
            _ = read(480, from: ring)
        }
        XCTAssertLessThanOrEqual(ring.available, before + 480)
    }

    /// Lost while there is still something to play, it is filled in: the
    /// sound after it keeps its place.
    func testSilenceForLostSoundKeepsThePlaceOfWhatFollows() {
        let ring = AudioRingBuffer(latency: AudioRenderer.Buffering.lowLatency.latency)
        write(stereo(frames: 48 * 30), to: ring)
        _ = read(480, from: ring)
        let before = ring.available
        ring.writeSilence(480)
        XCTAssertEqual(ring.available, before + 480)
    }
}
