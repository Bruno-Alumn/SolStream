import XCTest
import AppKit
import CryptoKit
@testable import AgentChannel
@testable import MediaSession
@testable import SolStreamClient

/// The stream closed as its first picture is decoded.
final class ClosedAtTheFirstPictureTests: XCTestCase {
    private var store: TemporaryPairings?
    override func setUpWithError() throws { store = try TemporaryPairings() }
    override func tearDown() { store = nil }

    /// The picture is decoded, and says so to the main thread, while that is
    /// busy with the click on Disconnect.
    func testTheDisplayIsLetSleep() throws {
        _ = NSApplication.shared
        let app = AppDelegate()
        let agent = AgentConnection(host: "::1", port: 9)
        let keys = MediaKeys(hostToClient: SymmetricKey(size: .bits256),
                             clientToHost: SymmetricKey(size: .bits256),
                             fixedHostToClient: Data(count: 6), fixedClientToHost: Data(count: 6),
                             sessionId: 1, hostAuth: Data(), clientAuth: Data())
        let session = StreamSession(host: "127.0.0.1", config: StreamConfig(audio: false),
                                    session: .init(keys: keys, port: 9, streaming: true, message: nil))
        app.agent = agent
        app.appWindows = [AppWindow.unshown(agent: agent)]
        app.session = session
        app.wire(session, host: "127.0.0.1", agent: agent)
        session.start()
        let stayAwake = app.stayAwake
        defer { stayAwake.release() }
        stayAwake.hold()

        session.enqueueVideo(try H264Keyframe.make(), isIdr: true)
        let end = Date().addingTimeInterval(10)
        while session.framesDecoded == 0, Date() < end { usleep(500) }
        XCTAssertEqual(session.framesDecoded, 1)
        app.leaveHost()
        XCTAssertFalse(stayAwake.isHeld, "let go of as the stream closed")
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertFalse(stayAwake.isHeld, "the display is kept on with no stream")
        XCTAssertNil(app.session)
        XCTAssertTrue(app.appWindows.isEmpty)
    }
}
