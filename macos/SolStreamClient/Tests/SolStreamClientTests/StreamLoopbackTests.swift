import XCTest
import AppKit
@testable import AgentChannel
@testable import MediaSession
@testable import SolStreamClient

/// A whole stream over a real socket of this machine: what is typed, what is
/// seen, and what is said when it stops.
final class StreamLoopbackTests: XCTestCase {

    // MARK: - Input, sound and the round trip

    private func openClient(_ host: MediaLoopbackHost) throws -> MediaClient {
        let client = MediaClient(keys: host.keys, host: "127.0.0.1", port: host.port, resendsVideo: true)
        XCTAssertTrue(client.start())
        addTeardownBlock { client.stop() }
        XCTAssertTrue(host.listen(5) { host.keyframesAsked == 1 })
        return client
    }

    /// The last key-up of a word, in a datagram that got lost with nothing
    /// typed after it, arrives all the same; and once the PC says it has it,
    /// it is sent no more.
    func testALostKeyUpArrivesAndStopsBeingSent() throws {
        let host = try MediaLoopbackHost()
        let client = try openClient(host)
        let down = SMTInput.key(code: 0x57, pressed: true, modifiers: [])
        let up = SMTInput.key(code: 0x57, pressed: false, modifiers: [])
        client.sendInput(down)
        XCTAssertTrue(host.listen(5) { host.input.count == 1 })
        host.report(heard: host.input.keys.max() ?? 0)
        _ = host.listen(0.1) { false }

        host.losesInput = 2
        client.sendInput(up)
        XCTAssertTrue(host.listen(5) { host.input.count == 2 }, "lost for good")
        XCTAssertEqual(host.losesInput, 0)
        let numbers = host.input.keys.sorted()
        XCTAssertEqual(numbers.map { host.input[$0] }, [down, up])

        host.report(heard: numbers[1])
        _ = host.listen(0.1) { false }   // what was already on its way
        let before = host.timesHeard
        _ = host.listen(0.4) { false }
        XCTAssertEqual(host.timesHeard, before, "sent again after the PC had it")
    }

    /// Held in a gap too long for the quick repeats, a key's release still
    /// gets there when the PC is heard again.
    func testAReleaseOutlastsAGapInTheNetwork() throws {
        let host = try MediaLoopbackHost()
        let client = try openClient(host)
        client.sendInput(SMTInput.key(code: 0x57, pressed: true, modifiers: []))
        XCTAssertTrue(host.listen(5) { host.input.count == 1 })
        let up = SMTInput.key(code: 0x57, pressed: false, modifiers: [])
        client.sendInput(up)
        host.losesInput = .max
        // Longer than the 300 ms for which every tick repeats it.
        _ = host.listen(0.6) { false }
        XCTAssertEqual(host.input.count, 1)
        host.losesInput = 0
        XCTAssertTrue(host.listen(2) { host.input.count == 2 }, "W is still down on the PC")
        XCTAssertEqual(host.input[host.input.keys.max() ?? 0], up)
    }

    func testSoundAndTheRoundTripAreHeard() throws {
        // Silent at first: it answers no ping yet.
        let host = try MediaLoopbackHost()
        let heard = Kept<SMTAudioPacket>(), stats = Kept<MediaClient.Stats>()
        let client = MediaClient(keys: host.keys, host: "127.0.0.1", port: host.port, resendsVideo: true)
        client.onAudio = { heard.add($0) }
        client.onStats = { stats.add($0) }
        XCTAssertTrue(client.start())
        defer { client.stop() }
        XCTAssertTrue(host.listen(5) { host.keyframesAsked == 1 })
        XCTAssertEqual(client.silentFor, 0, "never heard is not gone silent")
        XCTAssertFalse(client.hasHeardHost)

        host.pongAfter = 0.02
        let sent = SMTAudioPacket(format: .opus, sequence: 9, payload: Data([0x78, 1, 2, 3]))
        host.send(sent.plaintext)
        XCTAssertTrue(host.listen(5) { !heard.all.isEmpty })
        XCTAssertEqual(heard.all, [sent])
        XCTAssertTrue(client.hasHeardHost)
        XCTAssertTrue(host.listen(5) { (stats.all.last?.rttMs ?? 0) > 0 })
        XCTAssertGreaterThanOrEqual(stats.all.last?.rttMs ?? 0, 20)
        XCTAssertLessThan(stats.all.last?.rttMs ?? .infinity, 1000)
        // An answer to no ping of this Mac's -- from the future -- is not
        // taken for a round trip: wrapped round, this one says 5 s.
        let before = stats.all.last?.rttMs ?? 0
        host.pongAfter = nil
        host.send(Data([SMT.typePong]) + SMTPacket.be(0 &- 5_000_000, 8))
        host.report()
        _ = host.listen(0.3) { false }
        XCTAssertEqual(stats.all.last?.rttMs ?? 0, before, accuracy: 200)
    }

    // MARK: - The session

    private func open(_ host: MediaLoopbackHost) -> (StreamSession, Told) {
        let session = StreamSession(host: "127.0.0.1", config: StreamConfig(audio: false),
                                    session: .init(keys: host.keys, port: host.port,
                                                   streaming: true, message: nil))
        let told = Told()
        session.onPhase = { told.phases.append($0) }
        session.onLiveness = { told.liveness.append($0) }
        session.onHostConditions = { told.conditions.append($0) }
        session.onHostLetGo = { told.lettingsGo += 1 }
        session.start()
        addTeardownBlock { session.stop() }
        return (session, told)
    }

    /// The host listening, and saying its report if it does, with the main
    /// thread's own work done in between.
    private func run(_ host: MediaLoopbackHost, _ seconds: TimeInterval, reports: Bool = true,
                     conditions: UInt8 = 0, lettingsGo: UInt8 = 0, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { return false }
            if reports { host.report(conditions: conditions, lettingsGo: lettingsGo) }
            _ = host.listen(0.05) { false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        return true
    }

    /// The picture stops while the PC goes on talking: a keyframe is asked
    /// for and the window says so; with the keyframe it is live again. Then
    /// the PC ends the stream, and nothing more is said about it.
    func testAStallAsksForAKeyframeAndRecovers() throws {
        // Made first: the session's own limits run from when it opens.
        let picture = try H264Keyframe.make()
        let host = try MediaLoopbackHost()
        let (session, told) = open(host)
        XCTAssertEqual(told.phases, [.waitingForVideo])
        XCTAssertTrue(run(host, 5) { host.keyframesAsked > 0 })
        host.video(1, picture, idr: true)
        XCTAssertTrue(run(host, 5) { told.phases.last == .streaming })
        XCTAssertEqual(session.framesDecoded, 1)
        XCTAssertEqual(told.liveness, [])

        let asked = host.keyframesAsked
        XCTAssertTrue(run(host, 5) { !told.liveness.isEmpty && host.keyframesAsked > asked })
        guard case .stalled = told.liveness.first else { return XCTFail("\(told.liveness)") }
        host.video(2, picture, idr: true)
        XCTAssertTrue(run(host, 5) { told.liveness.last == .live })
        XCTAssertEqual(session.framesDecoded, 2)
        XCTAssertEqual(told.phases, [.waitingForVideo, .streaming], "said once a session")

        XCTAssertTrue(run(host, 5, conditions: 1, lettingsGo: 1) {
            told.conditions == [.noSoundDevice] && told.lettingsGo == 1
        })
        host.send(Data([SMT.typeBye]))
        XCTAssertTrue(run(host, 5, reports: false) { told.phases.count == 3 })
        XCTAssertEqual(told.phases.last, .failed(StreamSession.endedMessage(.hostEnded, reopens: false)))
        XCTAssertFalse(session.wentSilent)
        // The watchdog has stopped with it.
        let said = told.liveness.count
        XCTAssertFalse(run(host, 2, reports: false) { told.liveness.count > said })
    }

    /// A PC that goes quiet is waited for, not asked for a new stream, and
    /// after five seconds the stream has ended because it went silent; one
    /// never heard at all is said to be that.
    func testAPCThatGoesQuietEndsTheStream() throws {
        let picture = try H264Keyframe.make()
        let host = try MediaLoopbackHost(), unheard = try MediaLoopbackHost()
        let (session, told) = open(host)
        let (_, never) = open(unheard)
        XCTAssertTrue(run(host, 5) { host.keyframesAsked > 0 })
        host.video(1, picture, idr: true)
        XCTAssertTrue(run(host, 5) { told.phases.last == .streaming })
        XCTAssertFalse(session.isSilent)
        XCTAssertTrue(run(host, 3, reports: false) { session.isSilent })
        XCTAssertTrue(run(host, 10, reports: false) {
            told.phases.count == 3 && never.phases.count == 2
        })
        XCTAssertEqual(told.phases.last, .failed(StreamSession.endedMessage(.silent, reopens: false)))
        XCTAssertTrue(session.wentSilent)
        XCTAssertFalse(told.liveness.contains(.lost), "a new stream asked for of a PC that is not there")
        XCTAssertFalse(told.liveness.isEmpty)
        XCTAssertEqual(never.phases.last, .failed(StreamSession.endedMessage(
            .neverHeard, reopens: false, port: unheard.port)))
    }

    /// Closed here, the PC is told, so that it is free for the next Mac.
    func testStoppingTellsThePC() throws {
        let host = try MediaLoopbackHost()
        let (session, told) = open(host)
        XCTAssertTrue(run(host, 5) { host.keyframesAsked > 0 })
        session.stop()
        XCTAssertFalse(session.acceptsInput)
        XCTAssertTrue(host.listen(5) { host.byes > 0 })
        _ = run(host, 0.2, reports: false) { false }
        XCTAssertEqual(told.phases, [.waitingForVideo], "closed on purpose is not a failure")
    }

    /// What the session said, on the main thread.
    private final class Told {
        var phases: [StreamPhase] = []
        var liveness: [StreamSession.Liveness] = []
        var conditions: [HostConditions] = []
        var lettingsGo = 0
    }

    private final class Kept<Value> {
        private let lock = NSLock()
        private var values: [Value] = []
        func add(_ value: Value) { lock.lock(); values.append(value); lock.unlock() }
        var all: [Value] { lock.lock(); defer { lock.unlock() }; return values }
    }
}
