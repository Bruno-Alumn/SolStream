import AudioToolbox
import XCTest
@testable import AudioRenderer

/// When CoreAudio has stopped taking sound while packets go on arriving.
final class AudioStallTests: XCTestCase {
    private let second: UInt64 = 1_000_000_000
    private let tick: UInt64 = 20_000_000   // a packet every 20 ms

    /// Packets every 20 ms for `seconds`, starting at `from`, with nothing
    /// asked for. Whether any of them was called a stall.
    private func packets(from: UInt64, for seconds: Double, wasAsked: Bool = true,
                         since: inout UInt64, last: inout UInt64) -> Bool {
        var now = from
        var stalled = false
        while now < from + UInt64(seconds * 1e9) {
            stalled = AudioRenderer.stalled(askedLately: false, wasAsked: wasAsked,
                                            since: &since, lastPacket: &last, now: now) || stalled
            now += tick
        }
        return stalled
    }

    func testTwoSecondsOfPacketsWithNothingAskedForIsAStall() {
        var since: UInt64 = 0, last: UInt64 = 0
        XCTAssertFalse(packets(from: 10 * second, for: 1.9, since: &since, last: &last))
        XCTAssertTrue(packets(from: 10 * second + UInt64(1.9e9), for: 0.3,
                              since: &since, last: &last))
    }

    /// The host sends nothing while the PC is quiet: a short sound, three
    /// seconds of silence and the next sound are not two seconds of stall.
    func testASilenceBetweenSoundsIsNotAStall() {
        var since: UInt64 = 0, last: UInt64 = 0
        XCTAssertFalse(packets(from: 10 * second, for: 0.03, since: &since, last: &last))
        XCTAssertFalse(packets(from: 13 * second, for: 0.5, since: &since, last: &last))
    }

    /// A device that has not read once since the unit started is starting --
    /// an AirPlay speaker connecting -- not stalled.
    func testNothingIsAStallBeforeTheDeviceHasReadOnce() {
        var since: UInt64 = 0, last: UInt64 = 0
        XCTAssertFalse(packets(from: 10 * second, for: 5, wasAsked: false,
                               since: &since, last: &last))
    }

    /// Asked in between: the clock starts again.
    func testAskingResetsIt() {
        var since: UInt64 = 0, last: UInt64 = 0
        XCTAssertFalse(packets(from: 10 * second, for: 1.5, since: &since, last: &last))
        XCTAssertFalse(AudioRenderer.stalled(askedLately: true, wasAsked: true, since: &since,
                                             lastPacket: &last, now: 11 * second + UInt64(5e8)))
        XCTAssertFalse(packets(from: 11 * second + UInt64(5.2e8), for: 1.5,
                               since: &since, last: &last))
    }

    // MARK: - On an output, muted

    private var speaker: StandInSpeaker?

    override func tearDown() {
        speaker = nil
        super.tearDown()
    }

    private func output() throws -> AudioRenderer {
        let renderer = AudioRenderer()
        renderer.isMuted = true
        if let failure = renderer.failure { throw XCTSkip("no sound output here: \(failure)") }
        speaker = StandInSpeaker(for: renderer)
        let end = Date().addingTimeInterval(5)
        while !renderer.ringBuffer.wasAsked, Date() < end { usleep(10_000) }
        guard renderer.ringBuffer.wasAsked else {
            renderer.stop()
            throw XCTSkip("the sound output here asks for nothing")
        }
        return renderer
    }

    /// An output that says it started and never asks for anything: the sound
    /// was off for the session, and nothing said why.
    func testAnOutputThatNeverAsksIsStartedAgain() throws {
        let built = Date()
        let renderer = try output()
        defer { renderer.stop() }
        try renderer.deviceGoes()
        renderer.ringBuffer.forgetPlayed()
        let packet = [Int16](repeating: 200, count: 960).withUnsafeBytes { Data($0) }
        let start = Date()
        while !renderer.ringBuffer.wasAsked, Date().timeIntervalSince(start) < 15 {
            renderer.playAudio(packet)
            usleep(10_000)
        }
        XCTAssertTrue(renderer.ringBuffer.wasAsked, "never started again")
        XCTAssertGreaterThan(Date().timeIntervalSince(built), 5, "a slow speaker is given time")
    }

    /// A try asked for while an earlier one was still starting the output does
    /// not take down what that one started.
    func testALaterTryLeavesARunningOutputAlone() throws {
        let renderer = try output()
        defer { renderer.stop() }
        let unit = renderer.audioUnit
        renderer.retryQueue.sync { renderer.rebuild() }
        XCTAssertEqual(renderer.audioUnit, unit)
    }

    /// Closing a stream does not wait for a speaker that is slow to start, and
    /// the output is stopped and let go of once it has.
    func testStoppingDoesNotWaitForASlowDevice() throws {
        weak var gone: AudioRenderer?
        let slow = DispatchSemaphore(value: 0)
        try autoreleasepool {
            let renderer = try output()
            gone = renderer
            renderer.retryQueue.async { slow.wait() }
            let start = Date()
            renderer.stop()
            XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        }
        XCTAssertNotNil(gone, "let go of with its unit still to be stopped")
        slow.signal()
        let end = Date().addingTimeInterval(5)
        while gone != nil, Date() < end { usleep(10_000) }
        XCTAssertNil(gone)
    }

    /// The sound that waited as the output died is minutes old once there is
    /// one again. It was played first.
    func testWhatWaitedAsTheOutputDiedIsNotPlayedByTheNext() throws {
        let renderer = try output()
        defer { renderer.stop() }
        try renderer.deviceGoes()
        [Int16](repeating: 200, count: 9600).withUnsafeBufferPointer { renderer.ringBuffer.write($0) }
        XCTAssertGreaterThan(renderer.ringBuffer.available, 4800, "precondition")
        renderer.state.withLock { $0.running = false }
        renderer.retryQueue.sync { renderer.rebuild() }
        XCTAssertEqual(renderer.ringBuffer.available, 0)
    }

    /// The PC goes on sending while a headset takes its time to start: the
    /// sound was then two seconds behind the picture.
    func testSoundDoesNotPileUpWhileTheNextOutputIsSlowToStart() throws {
        let renderer = try output()
        defer { renderer.stop() }
        renderer.state.withLock { $0.running = false }
        renderer.retryQueue.sync { renderer.rebuild() }
        try renderer.deviceGoes()
        for _ in 0..<150 {
            [Int16](repeating: 200, count: 960).withUnsafeBufferPointer { renderer.ringBuffer.write($0) }
        }
        XCTAssertLessThan(renderer.ringBuffer.available, 48000 * 2 / 2, "half a second")
    }

    /// A queued `startAgain()` must not call `AudioOutputUnitStart` if the
    /// output returned to resting before the block ran on `retryQueue`.
    func testQueuedStartAgainSkipsStartWhenOutputRestedAgain() throws {
        let renderer = try output()
        defer { renderer.stop() }
        let unit = try XCTUnwrap(renderer.audioUnit)

        // Put the output cleanly into the resting state (HAL stopped + isResting == true).
        renderer.retryQueue.sync {
            AudioOutputUnitStop(unit)
            renderer.rest.withLock { state in
                _ = state.allow(true)
                _ = state.rests(at: DispatchTime.now().uptimeNanoseconds + OutputRest.quiet + 1)
            }
        }
        XCTAssertTrue(renderer.rest.withLock { $0.isResting })

        // Hold retryQueue while waking via `mayRest = false` (enqueuing startAgain),
        // then return to resting before releasing retryQueue.
        let gate = DispatchSemaphore(value: 0)
        renderer.retryQueue.async { gate.wait() }
        renderer.mayRest = false
        renderer.rest.withLock { state in
            _ = state.allow(true)
            _ = state.rests(at: DispatchTime.now().uptimeNanoseconds + OutputRest.quiet + 1)
        }
        gate.signal()
        renderer.retryQueue.sync {}

        var running: UInt32 = 1
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning,
                                          kAudioUnitScope_Global, 0, &running, &size)
        XCTAssertEqual(status, noErr)
        XCTAssertEqual(running, 0, "stale startAgain started the HAL unit while isResting == true")
    }
}
