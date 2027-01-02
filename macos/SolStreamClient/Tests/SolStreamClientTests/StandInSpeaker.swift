import AVFoundation
import SolStreamLogging
import XCTest
@testable import AudioRenderer

/// A sound device that is not there: asks a renderer whose unit is started for
/// 10 ms of sound every 10 ms, and throws it away.
///
/// On the renderer's own queue, where its units are built and let go of, so
/// that none is let go of while it is asked.
final class StandInSpeaker {
    private let timer: DispatchSourceTimer

    /// Nil where the tests use the Mac's own output.
    init?(for renderer: AudioRenderer) {
        guard !TestRun.mayUseTheMac else { return nil }
        timer = DispatchSource.makeTimerSource(queue: renderer.retryQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler { [weak renderer] in
            guard let renderer, let unit = renderer.audioUnit else { return }
            withExtendedLifetime(renderer) { Self.ask(unit) }
        }
        timer.resume()
    }

    deinit { timer.cancel() }

    private static func ask(_ unit: AudioUnit) {
        var isStarted: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        AudioUnitGetProperty(unit, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0,
                             &isStarted, &size)
        guard isStarted != 0 else { return }
        var format = AudioStreamBasicDescription()
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0,
                             &format, &size)
        let frames = AVAudioFrameCount(format.mSampleRate / 100)
        guard let taken = AVAudioFormat(streamDescription: &format)
            .flatMap({ AVAudioPCMBuffer(pcmFormat: $0, frameCapacity: frames) }) else {
            return XCTFail("no buffer for \(format)")
        }
        taken.frameLength = frames
        var flags = AudioUnitRenderActionFlags()
        var time = AudioTimeStamp()
        time.mFlags = .sampleTimeValid
        XCTAssertEqual(AudioUnitRender(unit, &flags, &time, 0, frames, taken.mutableAudioBufferList), noErr)
    }
}

extension AudioRenderer {
    /// As when the device goes: it has asked for the last time once this returns.
    func deviceGoes() throws {
        try retryQueue.sync {
            _ = AudioOutputUnitStop(try XCTUnwrap(audioUnit))
        }
    }
}
