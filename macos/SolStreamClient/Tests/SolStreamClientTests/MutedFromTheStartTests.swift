import AudioToolbox
import XCTest
@testable import AudioRenderer

/// The very first sound a muted output plays.
final class MutedFromTheStartTests: XCTestCase {
    func testTheFirstBufferOfAMutedGainIsSilent() {
        let gain = AudioGain()
        gain.isMuted = true
        var samples = [Int16](repeating: 20_000, count: 1024)
        samples.withUnsafeMutableBufferPointer { gain.apply(to: $0.baseAddress!, count: 1024, channels: 2) }
        XCTAssertEqual(samples.map { abs(Int($0)) }.max(), 0, "heard, with the sound muted")
    }

    /// A new level while it plays is a ramp from the old one, as ever, and
    /// after a rest there is no old one.
    func testMutedDuringARestIsSilentAfterIt() {
        let gain = AudioGain()
        func loudest() -> Int {
            var samples = [Int16](repeating: 20_000, count: 256)
            samples.withUnsafeMutableBufferPointer { gain.apply(to: $0.baseAddress!, count: 256, channels: 2) }
            return samples.map { abs(Int($0)) }.max()!
        }
        XCTAssertEqual(loudest(), 20_000)
        gain.isMuted = true
        XCTAssertGreaterThan(loudest(), 10_000, "a step is a click")
        gain.startOver()
        XCTAssertEqual(loudest(), 0)
    }

    /// The output starts anew after a rest, and when it is built again.
    func testTheGainStartsOverWithTheOutput() throws {
        for rests in [true, false] {
            let renderer = AudioRenderer()
            defer { renderer.stop() }
            if let failure = renderer.failure { throw XCTSkip(failure) }
            func loudest() -> Int {
                var samples = [Int16](repeating: 20_000, count: 256)
                samples.withUnsafeMutableBufferPointer {
                    renderer.gain.apply(to: $0.baseAddress!, count: 256, channels: 2)
                }
                return samples.map { abs(Int($0)) }.max()!
            }
            renderer.stop()
            renderer.retryQueue.sync {}   // the gain is this thread's from here
            XCTAssertEqual(loudest(), 20_000)
            renderer.isMuted = true
            if rests {
                renderer.rest.withLock {
                    $0 = OutputRest(startedAt: 1, allowed: true)
                    XCTAssertTrue($0.rests(at: DispatchTime.now().uptimeNanoseconds))
                }
                renderer.mayRest = false
            } else {
                renderer.state.withLock { $0 = (running: false, stopped: false) }
                renderer.rebuild()
                renderer.stop()
                renderer.retryQueue.sync {}
            }
            XCTAssertEqual(loudest(), 0, rests ? "after a rest" : "built again")
        }
    }

    /// The loudest sample the unit hands the device, which gets silence.
    private final class Tap {
        var peak: Float = 0, buffers = 0
        static let proc: AURenderCallback = { ref, flags, _, _, _, data in
            guard flags.pointee.contains(.unitRenderAction_PostRender), let data else { return noErr }
            let tap = Unmanaged<Tap>.fromOpaque(ref).takeUnretainedValue()
            tap.buffers += 1
            for buffer in UnsafeMutableAudioBufferListPointer(data) {
                guard let raw = buffer.mData else { continue }
                // The device's side of the unit: Float32, whatever goes in.
                for sample in UnsafeBufferPointer(start: raw.assumingMemoryBound(to: Float.self),
                                                  count: Int(buffer.mDataByteSize) / 4) {
                    tap.peak = max(tap.peak, abs(sample) * 32768)
                }
                memset(raw, 0, Int(buffer.mDataByteSize))
            }
            return noErr
        }
    }

    /// A Bluetooth headset takes a second to start, and its first buffer holds
    /// sound already.
    func testAStreamOpenedMutedOnASlowOutputIsSilent() throws {
        let packet = [Int16](repeating: 60, count: 960).withUnsafeBytes { Data($0) }
        for muted in [true, false] {
            // A device in use already asks the moment it is started; a few
            // tries find one that had not yet.
            var stopped: AudioRenderer?
            for _ in 0..<10 where stopped == nil {
                let one = AudioRenderer()
                if let failure = one.failure { throw XCTSkip(failure) }
                try one.deviceGoes()
                if one.ringBuffer.wasAsked { one.stop() } else { stopped = one }
            }
            guard let renderer = stopped else { throw XCTSkip("it asks before it can be stopped") }
            defer { renderer.stop() }
            renderer.isMuted = muted
            let tap = Tap()
            let unit: AudioUnit = try renderer.retryQueue.sync {
                let unit = try XCTUnwrap(renderer.audioUnit)
                AudioUnitAddRenderNotify(unit, Tap.proc, Unmanaged.passUnretained(tap).toOpaque())
                return unit
            }
            let speaker = StandInSpeaker(for: renderer)
            for i in 0..<60 {
                if i == 30 {
                    _ = renderer.retryQueue.sync { AudioOutputUnitStart(unit) }
                }
                renderer.playAudio(packet)
                usleep(10_000)
            }
            renderer.stop()
            renderer.retryQueue.sync {}   // the tap is heard for the last time
            withExtendedLifetime(speaker) {}
            try XCTSkipIf(tap.buffers == 0, "no output here")
            if muted {
                XCTAssertEqual(tap.peak, 0, "heard, with the sound muted")
            } else {
                XCTAssertGreaterThan(tap.peak, 50, "and heard without")
            }
        }
    }
}
