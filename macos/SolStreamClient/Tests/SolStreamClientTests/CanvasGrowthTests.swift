import AppKit
import XCTest
@testable import AgentChannel
@testable import MediaSession
@testable import SolStreamClient

/// An app opened on a MacBook and moved to a larger monitor: the PC's display
/// was left the size of the MacBook's screen until the app was opened again.
final class CanvasGrowthTests: XCTestCase {
    private static func display(_ width: Int, _ height: Int, x: Int = 0,
                                adapter: String = "Virtual Display Driver") -> RemoteDisplay {
        RemoteDisplay(name: "D", adapter: adapter, x: x, y: 0, width: width, height: height,
                      isPrimary: true, isCaptured: true)
    }

    // The pairing made here is not left for the tests after it.
    private var store: TemporaryPairings?
    override func setUpWithError() throws { store = try TemporaryPairings() }
    override func tearDown() { store = nil }

    private static let token = "00112233445566778899aabbccddeeff"

    // MARK: - What to ask for

    func testItGrowsForALargerScreenAndNeverShrinks() {
        let small = Self.display(3024, 1964)
        XCTAssertEqual(CanvasGrowth.size(for: small, screens: [CGSize(width: 3840, height: 2160)]),
                       CGSize(width: 3840, height: 2160))
        XCTAssertNil(CanvasGrowth.size(for: small, screens: [CGSize(width: 1920, height: 1080)]))
        XCTAssertNil(CanvasGrowth.size(for: small, screens: [CGSize(width: 3024, height: 1964)]))
        XCTAssertNil(CanvasGrowth.size(for: small, screens: []), "every window is in the Dock")
        // Wider but shorter: no less high than it is, for the windows there.
        XCTAssertEqual(CanvasGrowth.size(for: small, screens: [CGSize(width: 3440, height: 1440)]),
                       CGSize(width: 3440, height: 1964))
        // Windows on two screens: enough for both.
        XCTAssertEqual(CanvasGrowth.size(for: small, screens: [CGSize(width: 3440, height: 1440),
                                                               CGSize(width: 1600, height: 2560)]),
                       CGSize(width: 3440, height: 2560))
        XCTAssertNil(CanvasGrowth.size(for: Self.display(1920, 1080, adapter: "NVIDIA"),
                                       screens: [CGSize(width: 3840, height: 2160)]),
                     "somebody's monitor")
    }

    // MARK: - What to go on with

    func testADisplayOfAnotherSizeIsFollowedWhileItHoldsTheWindows() {
        let small = Self.display(3024, 1964)
        let tile = CGRect(x: 100, y: 100, width: 1200, height: 800)
        let grown = Self.display(3840, 2160, x: 500)
        XCTAssertEqual(CanvasGrowth.resized(small, in: [grown], tiles: [tile]), grown)
        XCTAssertNil(CanvasGrowth.resized(small, in: [small], tiles: [tile]), "the same size")
        XCTAssertNil(CanvasGrowth.resized(small, in: [], tiles: [tile]))
        let less = Self.display(1280, 720)
        XCTAssertEqual(CanvasGrowth.resized(small, in: [less], tiles: [tile]), less, "most of it is left")
        XCTAssertNil(CanvasGrowth.resized(small, in: [less],
                                          tiles: [tile, tile.offsetBy(dx: 1500, dy: 0)]),
                     "one of them is off it")
        XCTAssertNil(CanvasGrowth.resized(Self.display(3024, 1964, adapter: "NVIDIA"),
                                          in: [Self.display(3840, 2160, adapter: "NVIDIA")], tiles: [tile]))
    }

    /// A window that had the whole display has what there is of a smaller one,
    /// and room to grow on a larger one.
    func testAWindowGoesWithItsDisplaysSize() {
        let app = AppWindow.unshown()
        app.setTile(CGRect(x: 0, y: 0, width: 3600, height: 2338))
        app.displayMoved(to: Self.display(3840, 2160, x: 100))
        XCTAssertEqual(app.tile, CGRect(x: 100, y: 0, width: 3600, height: 2160))
        XCTAssertEqual(app.room.maxX, 3940)
        XCTAssertEqual(app.room.maxY, 2160)
    }

    // MARK: - The whole of it

    /// What a PC with a display of one size was asked while a window went to
    /// a screen that wants another.
    private struct Outcome {
        var canvases: [[String: Any]] = []
        var opens: [[String: Any]] = []
        var display: RemoteDisplay?
        var config: StreamConfig?
        var ended = false
    }

    /// - Parameter answer: what the PC does with the n-th request: its display's
    ///   size after it, and whether it says so.
    private func outcome(wanting wanted: CGSize, moves: Int = 1, waiting seconds: TimeInterval = 1.5,
                         answer: @escaping (Int) -> (size: CGSize, answers: Bool)) throws -> Outcome {
        _ = NSApplication.shared
        let gate = NSLock()
        var seen = Outcome()
        var size = CGSize(width: 3600, height: 2338)
        func displays() -> String {
            #"{"type":"displays","displays":[{"name":"D","adapter":"Virtual Display Driver","x":0,"y":0,"#
                + #""w":\#(Int(size.width)),"h":\#(Int(size.height)),"primary":true,"captured":true}]}"#
        }
        let host = ScriptedHost { _, connection in
            guard let channel = connection.greetAndAuthenticate(token: Self.token)?.channel else { return }
            func send(_ line: String) { connection.sendRecord(line, sealedBy: channel) }
            while let record = connection.readRecord(timeout: 10),
                  let plain = try? channel.openAsHost(record),
                  let request = ScriptedHost.json(String(decoding: plain, as: UTF8.self)) {
                let command = request["cmd"] as? String ?? ""
                gate.lock()
                defer { gate.unlock() }
                switch command {
                case "displays":
                    send(displays())
                case "canvas":
                    let (now, answers) = answer(seen.canvases.count)
                    seen.canvases.append(request)
                    size = now
                    send(#"{"type":"canvas","ok":\#(answers),"w":\#(Int(now.width)),"h":\#(Int(now.height))}"#)
                case "media":
                    if request["op"] as? String == "open" { seen.opens.append(request) }
                    send(#"{"type":"media","ok":false}"#)
                default:
                    send(#"{"type":"\#(command)","ok":true}"#)
                }
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let app = AppDelegate()
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        agent.connect()
        func spin(_ seconds: TimeInterval, until ready: () -> Bool = { false }) {
            let end = Date().addingTimeInterval(seconds)
            while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        spin(5) { agent.isConnected }
        XCTAssertTrue(agent.isConnected)
        app.agent = agent
        app.mediaRequest = .init()
        app.streamConfig = StreamConfig(audio: false)
        app.streamDisplay = Self.display(3600, 2338)
        app.streamHost = "::1"
        app.appWindows = [AppWindow.unshown(agent: agent)]
        app.canvasesWanted = { _, _ in [wanted] }
        app.pictureLive = true
        for _ in 0..<moves {
            app.screensChanged(after: 0.01)
            spin(seconds / Double(moves))
        }
        gate.lock()
        defer { gate.unlock() }
        seen.display = app.streamDisplay
        seen.config = app.streamConfig
        seen.ended = app.streamEnded
        app.leaveHost()
        return seen
    }

    func testTheStreamIsOpenedAgainAtTheLargerSize() throws {
        let larger = CGSize(width: 3840, height: 2400)
        let seen = try outcome(wanting: larger) { _ in (larger, true) }
        XCTAssertEqual(seen.canvases.count, 1)
        XCTAssertEqual(seen.canvases.first?["w"] as? Int, 3840)
        XCTAssertEqual(seen.canvases.first?["h"] as? Int, 2400)
        XCTAssertEqual(seen.canvases.first?["grow"] as? Int, 1)
        XCTAssertEqual(seen.display, Self.display(3840, 2400))
        XCTAssertEqual(seen.config?.width, 3840)
        XCTAssertEqual(seen.config?.height, 2400)
        XCTAssertGreaterThan(seen.opens.count, 0)
        XCTAssertEqual(seen.opens.first?["width"] as? Int, 3840)
        XCTAssertFalse(seen.ended)
    }

    /// Changed without a word of it: Windows took longer than the answer is
    /// waited for.
    func testASizeThePCDidNotOwnUpToIsFollowed() throws {
        let larger = CGSize(width: 3840, height: 2400)
        let seen = try outcome(wanting: larger) { _ in (larger, false) }
        XCTAssertEqual(seen.canvases.count, 1)
        XCTAssertEqual(seen.display, Self.display(3840, 2400))
        XCTAssertGreaterThan(seen.opens.count, 0)
        XCTAssertFalse(seen.ended)
    }

    /// One that says no is not asked at every move either.
    func testARefusalLeavesTheStreamAlone() throws {
        let same = CGSize(width: 3600, height: 2338)
        let seen = try outcome(wanting: CGSize(width: 3840, height: 2400), moves: 4) { _ in (same, false) }
        XCTAssertEqual(seen.canvases.count, 1)
        XCTAssertEqual(seen.opens.count, 0)
        XCTAssertFalse(seen.ended)
    }

    /// Nothing happens to the picture, and it is asked once however often the
    /// window is moved about.
    func testADisplayThatGetsNoLargerIsLeftAlone() throws {
        let same = CGSize(width: 3600, height: 2338)
        let seen = try outcome(wanting: CGSize(width: 3840, height: 2400), moves: 4) { _ in (same, true) }
        XCTAssertEqual(seen.canvases.count, 1)
        XCTAssertEqual(seen.display, Self.display(3600, 2338))
        XCTAssertEqual(seen.opens.count, 0)
        XCTAssertFalse(seen.ended)
    }

    func testASmallerScreenAsksForNothing() throws {
        let seen = try outcome(wanting: CGSize(width: 1920, height: 1080)) { _ in (.zero, true) }
        XCTAssertEqual(seen.canvases.count, 0)
    }
}

/// A token store of a test's own, until it lets go of it.
final class TemporaryPairings {
    private let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("solstream-pairings-\(UUID().uuidString)", isDirectory: true)
    private let namesBefore = TokenStore.namesDefaults

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        TokenStore.directoryOverride = folder
        TokenStore.namesDefaults = try XCTUnwrap(
            UserDefaults(suiteName: folder.appendingPathComponent("names").path))
    }

    deinit {
        TokenStore.directoryOverride = nil
        TokenStore.namesDefaults = namesBefore
        try? FileManager.default.removeItem(at: folder)
    }
}
