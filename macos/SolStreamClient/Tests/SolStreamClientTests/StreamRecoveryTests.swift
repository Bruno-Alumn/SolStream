import XCTest
@testable import AgentChannel
import MediaSession
@testable import SolStreamClient

/// How often a stream that keeps ending is restarted, and what is said when
/// one cannot be opened.
final class StreamRecoveryTests: XCTestCase {
    /// Five restarts in two minutes, then no more -- across pictures, which
    /// the per-attempt count was not: it reset at each first picture.
    func testRestartsAreLimitedInAWindowOfTime() {
        var restarts: [Date] = []
        let start = Date(timeIntervalSince1970: 1_000_000)
        for i in 0..<5 {
            XCTAssertFalse(AppDelegate.restartsExhausted(&restarts, now: start + Double(i) * 10))
        }
        XCTAssertTrue(AppDelegate.restartsExhausted(&restarts, now: start + 50))
        XCTAssertEqual(restarts.count, 5, "a refused restart is not counted")
        // Two minutes after the first, there is room again.
        XCTAssertFalse(AppDelegate.restartsExhausted(&restarts, now: start + 121))
    }

    /// Disconnect pressed as the stream was being stopped to restart it: the
    /// PC is let go of before the restart gets to ask it for a new one. That
    /// restart went on counting as under way, and no later stream could be
    /// restarted until SolStream was opened again.
    @MainActor
    func testLeavingThePCDuringARestartEndsIt() throws {
        _ = NSApplication.shared
        let app = AppDelegate()
        func startStreaming() -> AppWindow {
            let agent = AgentConnection(host: "::1", port: 9)
            app.agent = agent
            app.mediaRequest = .init()
            app.streamConfig = StreamConfig(audio: false)
            app.streamDisplay = RemoteDisplay(name: "D", adapter: "Virtual Display Driver",
                                              x: 0, y: 0, width: 3600, height: 2338,
                                              isPrimary: true, isCaptured: true)
            let window = AppWindow.unshown(agent: agent)
            app.appWindows = [window]
            return window
        }
        try autoreleasepool {
            _ = startStreaming()
            app.recoverMedia(host: "::1", agent: try XCTUnwrap(app.agent))
            XCTAssertTrue(app.recoveringMedia)
            app.leaveHost()
            XCTAssertNil(app.agent)
        }
        let end = Date().addingTimeInterval(5)
        while app.recoveringMedia, Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(app.recoveringMedia, "the next stream could not be restarted")
    }

    /// A restart still waiting for the PC when its stream ends is the next
    /// stream's no more: it neither stands in the way of that one's restart,
    /// nor ends it, nor puts its own trouble over the windows.
    @MainActor
    func testARestartOfAStreamThatEndedLeavesTheNextAlone() throws {
        _ = NSApplication.shared
        let app = AppDelegate()
        func startStreaming() -> (AgentConnection, AppWindow) {
            let agent = AgentConnection(host: "::1", port: 9)
            app.agent = agent
            app.mediaRequest = .init()
            app.streamConfig = StreamConfig(audio: false)
            app.streamDisplay = RemoteDisplay(name: "D", adapter: "Virtual Display Driver",
                                              x: 0, y: 0, width: 3600, height: 2338,
                                              isPrimary: true, isCaptured: true)
            let window = AppWindow.unshown(agent: agent)
            app.appWindows = [window]
            return (agent, window)
        }
        let (first, _) = startStreaming()
        app.recoverMedia(host: "::1", agent: first)
        XCTAssertTrue(app.recoveringMedia)
        app.leaveHost()
        XCTAssertFalse(app.recoveringMedia, "the next stream could not be restarted")

        // The first one's answer comes with the second stream up.
        let (_, window) = startStreaming()
        window.metalView?.hideStatus()
        XCTAssertEqual(window.metalView?.isShowingStatus, false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(window.metalView?.isShowingStatus, false,
                       "the first stream's trouble was put over the second")
        withExtendedLifetime(first) {}
        app.leaveHost()
    }

    /// The PC left while the question about its monitor was up, or as the
    /// stream was being asked for: updates are not held up by a stream that
    /// never comes.
    @MainActor
    func testLeavingThePCAsAnAppOpensDoesNotHoldUpdates() {
        _ = NSApplication.shared
        let app = AppDelegate()
        let agent = AgentConnection(host: "::1", port: 9)
        app.agent = agent
        let before = Updater.shared.session
        defer { Updater.shared.session = before }
        app.openApps(host: "::1", agent: agent, targets: [],
                     display: RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 0, y: 0,
                                            width: 3600, height: 2338, isPrimary: true,
                                            isCaptured: true),
                     config: StreamConfig(audio: false))
        app.leaveHost()
        XCTAssertEqual(Updater.shared.session, .none)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(Updater.shared.session, .none, "updates wait for a stream that never came")
    }

    /// While the PC stays away the card says why, in the channel's words -- not
    /// for a drop that is over in a few seconds.
    func testAReconnectThatKeepsFailingSaysWhy() {
        var trouble = ReconnectTrouble()
        func detail(_ what: AppDelegate.StreamTrouble) -> AppDelegate.StreamNotice {
            AppDelegate.notice(for: what, channel: .returning, host: "DESKTOP-PC",
                               canRestart: true, finalErrorShown: false,
                               channelTrouble: trouble.message)
        }
        let waiting = AppDelegate.StreamNotice.status(
            title: "Reconnecting…", detail: "Waiting for DESKTOP-PC to answer")
        XCTAssertFalse(trouble.failed("The connection dropped."))
        XCTAssertFalse(trouble.failed("No answer from DESKTOP-PC."))
        XCTAssertFalse(trouble.failed("No answer from DESKTOP-PC."))
        XCTAssertEqual(detail(.lost), waiting)
        XCTAssertTrue(trouble.shouldLook, "and the PC is looked for elsewhere")
        XCTAssertTrue(trouble.failed("No answer from DESKTOP-PC."))
        let why = AppDelegate.StreamNotice.status(title: "Reconnecting…",
                                                  detail: "No answer from DESKTOP-PC.")
        // The watchdog, speaking later, does not put the old words back.
        XCTAssertEqual(detail(.lost), why)
        XCTAssertEqual(detail(.stalled(seconds: 60)), why)
        XCTAssertFalse(trouble.failed("No answer from DESKTOP-PC."), "said once")
        XCTAssertTrue(trouble.failed("SolStream isn't running there."), "the PC woke up")
        trouble.cameBack()
        XCTAssertFalse(trouble.shouldLook)
        XCTAssertEqual(detail(.lost), waiting)
        XCTAssertFalse(trouble.failed("No answer from DESKTOP-PC."), "counted afresh")
    }

    /// Once the channel is up, or gone for good, its earlier trouble is not news.
    func testTheReasonIsOnlySaidWhileReconnecting() {
        XCTAssertEqual(AppDelegate.notice(for: .lost, channel: .up, host: "x", canRestart: true,
                                          finalErrorShown: false, channelTrouble: "No answer."),
                       .restart)
        XCTAssertEqual(AppDelegate.notice(for: .lost, channel: .gone, host: "x", canRestart: true,
                                          finalErrorShown: true, channelTrouble: "No answer."),
                       .keep)
    }

    /// Each reason the stream could not be opened says what to do about it.
    func testEachStartFailureSaysWhatToDo() {
        let unresolved = StreamSession.startFailureText(.unresolved, host: "DESKTOP-PC")
        XCTAssertTrue(unresolved.contains("couldn't find DESKTOP-PC"))
        XCTAssertTrue(unresolved.contains("online"))
        let ipv6 = StreamSession.startFailureText(.noIPv4, host: "DESKTOP-PC")
        XCTAssertTrue(ipv6.contains("IPv4"))
        XCTAssertTrue(ipv6.contains("100."))
        XCTAssertFalse(ipv6.contains("quit and reopen"))
        XCTAssertTrue(StreamSession.startFailureText(.socket, host: "x").contains("quit and reopen"))
        XCTAssertTrue(StreamSession.startFailureText(.noRoute, host: "x").contains("network"))
        XCTAssertTrue(StreamSession.startFailureText(nil, host: "x").contains("Try Again"))
    }

    /// HEVC chosen on a Mac that cannot decode it: asked for again as it was,
    /// each restart failed as the last had. Not for one that showed a picture,
    /// or whose keyframes the network lost.
    /// What that is decided on: the keyframes the decoder was given, and no
    /// other pictures.
    func testKeyframesGivenToTheDecoderAreCounted() {
        let session = AppWindow.unshownSession()
        XCTAssertEqual(session.keyframesTried, 0)
        func give(isIdr: Bool, until count: UInt64) {
            session.enqueueVideo(Data([0, 0, 0, 1, 0x40, 0x01, 0x0C]), isIdr: isIdr)
            // One at a time: a keyframe takes the place of what waits before it.
            let end = Date().addingTimeInterval(5)
            while session.keyframesTried < count, Date() < end { usleep(1000) }
        }
        give(isIdr: true, until: 1)
        give(isIdr: false, until: 1)
        give(isIdr: true, until: 2)
        XCTAssertEqual(session.keyframesTried, 2)
    }

    func testAStreamThisMacCannotDecodeIsAskedForInH264() {
        XCTAssertTrue(AppDelegate.fallsBackToH264(codec: .hevc, keyframes: 2, decoded: 0))
        XCTAssertFalse(AppDelegate.fallsBackToH264(codec: .hevc, keyframes: 2, decoded: 1))
        XCTAssertFalse(AppDelegate.fallsBackToH264(codec: .hevc, keyframes: 1, decoded: 0))
        XCTAssertFalse(AppDelegate.fallsBackToH264(codec: .hevc, keyframes: 0, decoded: 0))
        XCTAssertFalse(AppDelegate.fallsBackToH264(codec: .h264, keyframes: 2, decoded: 0))
    }
}
