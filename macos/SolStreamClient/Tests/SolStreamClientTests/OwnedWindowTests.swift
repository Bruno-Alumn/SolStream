import AppKit
import Network
import XCTest
@testable import AgentChannel
@testable import InputCapture
@testable import MediaSession
@testable import SolStreamClient
@testable import VideoDecoder

/// A dialog of a streamed app, followed on a PC that is a real one on
/// loopback. No window is put on screen.
final class OwnedWindowTests: XCTestCase {
    private var store: TemporaryPairings?
    override func setUpWithError() throws {
        _ = NSApplication.shared
        store = try TemporaryPairings()
    }
    override func tearDown() { store = nil }

    private static let token = "00112233445566778899aabbccddeeff"
    private let display = RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 0, y: 0,
                                        width: 3600, height: 2338, isPrimary: true, isCaptured: true)

    private func dialog(on agent: AgentConnection, over parent: AppWindow,
                        in session: StreamSession? = nil) -> OwnedWindow {
        OwnedWindow(session: session ?? AppWindow.unshownSession(), agent: agent,
                    opened: OpenedWindow(id: 2, parent: 1, pid: 1, owned: true, x: 100, y: 100,
                                         width: 400, height: 300, title: "Save As"),
                    display: display, parent: parent)
    }

    private func waitUntil(_ what: String, _ holds: () -> Bool) {
        let end = Date().addingTimeInterval(20)
        while !holds(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(holds(), what)
    }

    /// What the PC says of the dialog, asked for from the host's thread.
    private final class Said {
        private let lock = NSLock()
        private var reply = ""
        private var count = 0
        func say(_ text: String) { lock.lock(); reply = text; lock.unlock() }
        func answer() -> String { lock.lock(); defer { lock.unlock() }; count += 1; return reply }
        var asked: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    /// It goes where the PC's dialog goes, stays through an answer that says
    /// nothing, and closes with it, once.
    func testItFollowsTheDialogAndClosesWithIt() throws {
        let said = Said()
        said.say(#"{"type":"window","ok":true,"alive":true,"visible":true,"x":140,"y":160,"w":500,"h":320}"#)
        let host = ScriptedHost { _, connection in
            guard let session = connection.greetAndAuthenticate(token: Self.token) else { return }
            while let record = connection.readRecord(timeout: 60),
                  let plain = try? session.channel.openAsHost(record),
                  let request = ScriptedHost.json(String(decoding: plain, as: UTF8.self)),
                  let command = request["cmd"] as? String {
                connection.sendRecord(command == "window" ? said.answer()
                                        : command == "ping" ? #"{"type":"pong"}"#
                                        : #"{"type":"\#(command)","ok":false}"#,
                                      sealedBy: session.channel)
            }
        }
        let port = try host.start()
        defer { host.stop() }
        TokenStore.set(Self.token, for: "::1")
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        agent.connect()
        waitUntil("connected") { agent.isSessionUp }

        let parent = AppWindow.unshown()
        defer { parent.close() }
        let dialog = dialog(on: agent, over: parent)
        var closed = 0
        dialog.onClose = { closed += 1 }
        let view = try XCTUnwrap(dialog.window?.contentView as? MetalView)
        let before = view.sourceRect
        dialog.startPolling()
        waitUntil("moved") { dialog.frame == CGRect(x: 140, y: 160, width: 500, height: 320) }
        XCTAssertNotEqual(view.sourceRect, before, "shows where the dialog was")
        XCTAssertEqual(dialog.inputCapture?.sourceRect, view.sourceRect, "clicks land where they look to")

        // Nothing sensible: neither moved nor gone.
        said.say(#"{"type":"window","ok":true,"alive":true,"x":0,"y":0,"w":0,"h":0}"#)
        var asked = said.asked
        waitUntil("asked again") { said.asked >= asked + 2 }
        XCTAssertEqual(dialog.frame.size, CGSize(width: 500, height: 320))
        XCTAssertFalse(dialog.isClosing)

        said.say(#"{"type":"window","ok":true,"alive":false}"#)
        waitUntil("closed") { closed > 0 }
        XCTAssertTrue(dialog.isClosing)
        dialog.hostWindowClosed(noticedBy: "push")
        asked = said.asked
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(said.asked, asked, "still asking after a dialog that has gone")
    }

    /// The stream started again under it: pictures and keys go by the new one.
    func testItGoesOverToANewStream() throws {
        let agent = AgentConnection(host: "::1", port: 9)
        let parent = AppWindow.unshown()
        defer { parent.close() }
        let old = AppWindow.unshownSession(), fresh = AppWindow.unshownSession()
        let dialog = dialog(on: agent, over: parent, in: old)
        XCTAssertEqual(old.viewCount, 1)
        dialog.rebind(to: fresh)
        XCTAssertEqual(old.viewCount, 0)
        XCTAssertEqual(fresh.viewCount, 1)
        dialog.close()
        XCTAssertEqual(fresh.viewCount, 0, "a closed dialog is still drawn")
        // One already closed is left alone.
        dialog.rebind(to: old)
        XCTAssertEqual(old.viewCount, 0)
    }

    /// The capture display moves on the PC's desktop, and Windows takes the
    /// dialog along.
    func testItMovesAlongWithTheDisplay() {
        let agent = AgentConnection(host: "::1", port: 9)
        let parent = AppWindow.unshown()
        defer { parent.close() }
        let moved = RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 5000, y: 200,
                                  width: 3600, height: 2338, isPrimary: true, isCaptured: true)
        let on = dialog(on: agent, over: parent)
        on.displayMoved(to: moved)
        XCTAssertEqual(on.frame, CGRect(x: 5100, y: 300, width: 400, height: 300))
        // And back.
        on.displayMoved(to: display)
        XCTAssertEqual(on.frame, CGRect(x: 100, y: 100, width: 400, height: 300))
        on.close()
    }

    /// Restoring a minimized window routes deferred dialogs through the
    /// delegate's `missedOpens` / `followMissed` path so a transient disconnect
    /// (`status == nil`) keeps them instead of permanently discarding them.
    @MainActor
    func testDeminiaturizeRoutesDeferredDialogsThroughDelegateAndPreservesOnDisconnect() {
        _ = NSApplication.shared
        let app = AppDelegate()
        let agent = AgentConnection(host: "::1", port: 9)
        let parent = AppWindow.unshown(agent: agent)
        defer { app.appWindows = []; parent.close() }
        app.appWindows = [parent]
        app.agent = agent
        parent.onDeferredOwnedReady = { [weak app] waiting in
            app?.followDeferred(waiting)
        }

        let deferred = OpenedWindow(id: 777, parent: parent.remoteWindowID, pid: 10,
                                    owned: true, x: 100, y: 100, width: 400, height: 300,
                                    title: "Save?")
        parent.deferOwnedForTesting(deferred)
        parent.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification))

        // Wait for disconnected windowStatus(id:) -> nil to re-add to missedOpens.
        let end = Date().addingTimeInterval(5)
        while app.missedOpens.windows.isEmpty, Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(app.missedOpens.windows.map(\.id), [777],
                       "deferred dialog was discarded on transient disconnect")
    }

    /// Neither `mirror(_:)` nor an in-flight `windowDidDeminiaturize` reply
    /// may attach a live `OwnedWindow` on top of a stream error card.
    func testMirrorAndDeminiaturizeDoNotAttachDialogOverErrorCard() throws {
        let release = DispatchSemaphore(value: 0)
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            while let request = ScriptedHost.json(connection.readLine(timeout: 5)) {
                switch request["cmd"] as? String {
                case "window":
                    _ = release.wait(timeout: .now() + 5)
                    connection.send(#"{"type":"window","ok":true,"alive":true,"visible":true,"minimized":false,"x":100,"y":100,"w":400,"h":300}"#)
                default:
                    connection.send(#"{"type":"pong"}"#)
                }
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        agent.connect()
        waitUntil("connected") { agent.isSessionUp }

        let parent = AppWindow.unshown(agent: agent)
        defer { parent.close() }
        let deferred = OpenedWindow(id: 778, parent: parent.remoteWindowID, pid: 10,
                                    owned: true, x: 100, y: 100, width: 400, height: 300,
                                    title: "Save?")
        parent.deferOwnedForTesting(deferred)
        parent.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification))

        // Error card goes up while windowStatus is still in flight.
        parent.setError("Lost the connection")
        XCTAssertNil(parent.mirror(deferred), "mirror must refuse while error card is shown")

        release.signal()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(parent.ownedWindows.isEmpty,
                      "in-flight deminiaturize reply attached a dialog over the error card")

        // When live frames resume before first placement finishes, hideStatus()
        // clears the error card immediately so mirroring works again.
        parent.hideStatus()
        XCTAssertFalse(parent.metalView?.isShowingError ?? true)
        XCTAssertNotNil(parent.mirror(deferred))
        XCTAssertEqual(parent.ownedWindows.count, 1)
    }
}
