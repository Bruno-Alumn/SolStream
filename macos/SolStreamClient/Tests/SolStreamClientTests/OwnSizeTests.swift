import AppKit
import CryptoKit
import XCTest
@testable import AgentChannel
@testable import MediaSession
@testable import SolStreamClient

extension AppWindow {
    /// A window on a PC that is not there: never connected, and never shown.
    static func unshown(size: CGSize = CGSize(width: 800, height: 600),
                        agent: AgentConnection = AgentConnection(host: "::1", port: 9)) -> AppWindow {
        let keys = MediaKeys(hostToClient: SymmetricKey(size: .bits256),
                             clientToHost: SymmetricKey(size: .bits256),
                             fixedHostToClient: Data(count: 6), fixedClientToHost: Data(count: 6),
                             sessionId: 1, hostAuth: Data(), clientAuth: Data())
        let session = StreamSession(host: "::1", config: StreamConfig(audio: false),
                                    session: .init(keys: keys, port: 9, streaming: false,
                                                   message: nil))
        return AppWindow(
            session: session, agent: agent,
            remote: RemoteWindow(id: 1, pid: 1, title: "A", className: "A", x: 0, y: 0,
                                 width: Int(size.width), height: Int(size.height),
                                 isOccluded: false, occludedBy: nil, captionInset: 0),
            display: RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 0, y: 0,
                                   width: 3600, height: 2338, isPrimary: true, isCaptured: true),
            tile: CGRect(origin: .zero, size: size))
    }
}

/// An app with a fixed size that gives its window another: "Show details",
/// a sign-in window that becomes the main one.
final class OwnSizeTests: XCTestCase {
    func testThePushIsUnderstood() {
        XCTAssertTrue(AgentConnection.understoodPushes.split(separator: " ").contains("resized"))
        XCTAssertTrue(AgentConnection.skippablePushes.contains("resized"))
    }

    /// Held at one size, as the window of an app that can't be resized is.
    func testTheWindowFollowsAndIsNoLongerHeld() throws {
        let app = AppWindow.unshown()
        let window = try XCTUnwrap(app.window)
        let held = try XCTUnwrap(window.contentView).bounds.size
        window.contentMinSize = held
        window.contentMaxSize = held
        window.styleMask.remove(.resizable)
        let scale = 800 / held.width
        app.hostResizedItself(to: CGSize(width: 800, height: 900))
        XCTAssertEqual(window.contentView?.bounds.size, CGSize(width: held.width, height: 900 / scale))
        app.hostResizedItself(to: CGSize(width: 500, height: 400))
        XCTAssertEqual(window.contentView?.bounds.size,
                       CGSize(width: 500 / scale, height: 400 / scale))
    }

    func testAWindowThatGrewIsKeptOnTheScreen() {
        let visible = CGRect(x: 0, y: 80, width: 1440, height: 795)
        func place(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGPoint {
            AppWindow.onScreen(CGRect(x: x, y: y, width: w, height: h), visible: visible)
        }
        XCTAssertEqual(place(200, 200, 400, 300), CGPoint(x: 200, y: 200), "whole already")
        XCTAssertEqual(place(200, 20, 400, 300), CGPoint(x: 200, y: 80), "up from the Dock")
        XCTAssertEqual(place(1300, 200, 400, 300), CGPoint(x: 1040, y: 200))
        XCTAssertEqual(place(200, 0, 2000, 1000), CGPoint(x: 0, y: -125),
                       "larger than the screen: its title bar and left edge")
    }
}
