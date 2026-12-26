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

    func testItIsAskedAboutForAScreenThatWantsMore() {
        let small = Self.display(3024, 1964)
        let large = CGSize(width: 3840, height: 2160)
        XCTAssertEqual(CanvasGrowth.size(for: small, screens: [large]), large)
        XCTAssertNil(CanvasGrowth.size(for: small, screens: [CGSize(width: 1920, height: 1080)]))
        XCTAssertNil(CanvasGrowth.size(for: small, screens: [CGSize(width: 3024, height: 1964)]))
        XCTAssertNil(CanvasGrowth.size(for: small, screens: []), "every window is in the Dock")
        // Windows on two screens: enough for both.
        XCTAssertEqual(CanvasGrowth.size(for: small, screens: [CGSize(width: 3440, height: 1440),
                                                               CGSize(width: 1600, height: 2560)]),
                       CGSize(width: 3440, height: 2560))
        XCTAssertNil(CanvasGrowth.size(for: Self.display(1920, 1080, adapter: "NVIDIA"), screens: [large]),
                     "somebody's monitor")
    }

    func testWhatIsWorthAMomentWithoutAPicture() {
        let four = CGSize(width: 3840, height: 2160), book = CGSize(width: 3456, height: 2234)
        let tile = CGRect(x: 0, y: 0, width: 1200, height: 800)
        func isWorth(_ offered: CGSize, from display: RemoteDisplay, _ screen: CGSize,
                     had: [CGSize] = [], tile: CGRect = tile) -> Bool {
            CanvasGrowth.isWorth(offered, for: display, screens: [screen], had: had, tiles: [tile])
        }
        XCTAssertTrue(isWorth(four, from: Self.display(3024, 1964), four))
        // Wider and shorter than it is, as the sizes on offer are.
        XCTAssertTrue(isWorth(four, from: Self.display(3600, 2338), four))
        XCTAssertFalse(isWorth(four, from: Self.display(3600, 2338), four, had: [four]), "to and fro")
        XCTAssertFalse(isWorth(CGSize(width: 3600, height: 2338), from: Self.display(3600, 2338), four))
        XCTAssertFalse(isWorth(CGSize(width: 3600, height: 2338), from: Self.display(3840, 2160), book),
                       "a thirtieth of the height")
        XCTAssertFalse(isWorth(CGSize(width: 2560, height: 1600), from: Self.display(3024, 1964), four))
        XCTAssertFalse(isWorth(four, from: Self.display(3600, 2338), four,
                               tile: CGRect(x: 0, y: 2100, width: 1200, height: 238)),
                       "a window would be off the display")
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

    /// A PC with a virtual display, and what it was asked.
    private final class PC {
        private let gate = NSCondition()
        static let patience: TimeInterval = 30
        private var seen: [String] = []
        private var shown: CGSize
        /// What its display would become for a size asked for; nil from a host
        /// from before it could be asked.
        var offers: (CGSize) -> CGSize? = { $0 }
        var isFullScreen = false
        /// What it is asked and does not answer until this is nil again.
        var holds: String? {
            get { locked { held } }
            set {
                locked { held = newValue }
                gate.broadcast()
            }
        }
        private var held: String?
        /// Whether it says that it changed its display.
        var answers = true
        /// Whether it lets go of the connection when it is to change it, once.
        var hangsUp = false

        init(_ size: CGSize) { shown = size }

        private func locked<T>(_ body: () -> T) -> T {
            gate.lock()
            defer { gate.unlock() }
            return body()
        }
        var log: [String] { locked { seen } }
        var size: CGSize {
            get { locked { shown } }
            set { locked { shown = newValue } }
        }

        func answer(_ request: [String: Any]) -> String? {
            func said(_ what: String, _ size: CGSize) { locked { seen.append("\(what) \(Self.text(size))") } }
            func size(_ width: String, _ height: String) -> CGSize {
                CGSize(width: request[width] as? Int ?? 0, height: request[height] as? Int ?? 0)
            }
            let command = request["cmd"] as? String ?? ""
            func waitWhileHeld() {
                let limit = Date().addingTimeInterval(PC.patience)
                locked { while held == command, gate.wait(until: limit) {} }
            }
            switch command {
            case "displays":
                let now = self.size
                return #"{"type":"displays","displays":[{"name":"D","adapter":"Virtual Display Driver","x":0,"y":0,"#
                    + #""w":\#(Int(now.width)),"h":\#(Int(now.height)),"primary":true,"captured":true}]}"#
            case "canvasLook":
                let wanted = size("w", "h")
                said("look", wanted)
                waitWhileHeld()
                guard let offered = offers(wanted) else { return #"{"type":"error","message":"unknown cmd"}"# }
                return #"{"type":"canvasLook","ok":true,"w":\#(Int(offered.width)),"h":\#(Int(offered.height)),"#
                    + #""fullScreen":\#(isFullScreen)}"#
            case "canvas":
                let wanted = size("w", "h")
                said("canvas", wanted)
                if hangsUp {
                    hangsUp = false
                    return nil
                }
                waitWhileHeld()
                self.size = offers(wanted) ?? wanted
                return #"{"type":"canvas","ok":\#(answers),"w":\#(Int(wanted.width)),"h":\#(Int(wanted.height))}"#
            case "media":
                if request["op"] as? String == "open" { said("open", size("width", "height")) }
                return #"{"type":"media","ok":false}"#
            default:
                return #"{"type":"\#(command)","ok":true}"#
            }
        }

        static func text(_ size: CGSize) -> String { "\(Int(size.width))x\(Int(size.height))" }
    }

    private static let book = CGSize(width: 3024, height: 1964)
    private static let monitor = CGSize(width: 3840, height: 2160)

    /// For `seconds`, however late the machine gets to it.
    private static func spin(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        repeat { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) } while Date() < end
    }

    /// Until `ready`, which on a busy Mac can take its time.
    private static func wait(until ready: () -> Bool) {
        let end = Date().addingTimeInterval(PC.patience)
        while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    /// A stream from `pc`, with its picture up and a window on a screen that
    /// wants `wanted`.
    private func streaming(from pc: PC, wanting wanted: CGSize = monitor,
                           _ body: (AppDelegate, AgentConnection) throws -> Void) throws {
        _ = NSApplication.shared
        let host = ScriptedHost { _, connection in
            guard let channel = connection.greetAndAuthenticate(token: Self.token)?.channel else { return }
            while let record = connection.readRecord(timeout: 10),
                  let plain = try? channel.openAsHost(record),
                  let request = ScriptedHost.json(String(decoding: plain, as: UTF8.self)) {
                guard let answer = pc.answer(request) else { return connection.close() }
                connection.sendRecord(answer, sealedBy: channel)
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let app = AppDelegate()
        let agent = AgentConnection(host: "::1", port: port, token: Self.token)
        defer { agent.disconnect() }
        agent.connect()
        Self.wait { agent.isConnected }
        XCTAssertTrue(agent.isConnected)
        var listed = false
        agent.refreshDisplays { _ in DispatchQueue.main.async { listed = true } }
        Self.wait { listed }
        let size = pc.size
        app.agent = agent
        app.mediaRequest = .init()
        app.mediaRequest?.width = Int(size.width)
        app.mediaRequest?.height = Int(size.height)
        app.streamConfig = StreamConfig(audio: false)
        app.streamDisplay = Self.display(Int(size.width), Int(size.height))
        app.streamHost = "::1"
        app.appWindows = [AppWindow.unshown(agent: agent)]
        app.canvasesWanted = { _, _ in [wanted] }
        app.pictureLive = true
        try body(app, agent)
        app.leaveHost()
    }

    func testTheStreamIsOpenedAgainAtTheLargerSize() throws {
        let pc = PC(Self.book)
        try streaming(from: pc) { app, _ in
            Self.wait { pc.log.count >= 3 }
            XCTAssertEqual(pc.log, ["look 3840x2160", "canvas 3840x2160", "open 3840x2160"])
            XCTAssertEqual(app.streamDisplay, Self.display(3840, 2160))
            XCTAssertEqual(app.streamConfig?.width, 3840)
            XCTAssertEqual(app.streamConfig?.height, 2160)
            XCTAssertFalse(app.streamEnded)
        }
    }

    /// Changed without a word of it, or not changed at all: the stream is
    /// opened at the size the display has.
    func testAChangeThePCDoesNotOwnUpToIsFollowed() throws {
        let pc = PC(Self.book)
        pc.answers = false
        try streaming(from: pc) { app, _ in
            Self.wait { pc.log.count >= 3 }
            XCTAssertEqual(pc.log.last, "open 3840x2160")
            XCTAssertEqual(app.streamDisplay, Self.display(3840, 2160))
        }
    }

    /// Nothing happens to the picture, and it is asked once however often the
    /// window is moved about.
    func testADisplayThatGetsNoLargerIsLeftAlone() throws {
        let pc = PC(Self.book)
        pc.offers = { _ in Self.book }
        try streaming(from: pc) { app, _ in
            for _ in 0..<4 {
                app.screensChanged(after: 0.01)
                Self.spin(0.3)
            }
            XCTAssertEqual(pc.log, ["look 3840x2160"])
            XCTAssertTrue(app.pictureLive)
        }
    }

    /// It would have changed the display, to one narrower if need be.
    func testAnOlderHostIsNotAskedToChangeAnything() throws {
        let pc = PC(Self.monitor)
        pc.offers = { _ in nil }
        try streaming(from: pc, wanting: CGSize(width: 3456, height: 2234)) { app, _ in
            Self.spin(1.2)
            XCTAssertEqual(pc.log, ["look 3456x2234"])
            XCTAssertTrue(app.pictureLive)
        }
    }

    func testASmallerScreenAsksForNothing() throws {
        let pc = PC(Self.book)
        try streaming(from: pc, wanting: CGSize(width: 1920, height: 1080)) { _, _ in
            Self.spin(1)
            XCTAssertEqual(pc.log, [])
        }
    }

    /// A film, or a game: left alone, and looked at again after another move.
    func testAnAppInFullScreenIsNotThrownOutOfIt() throws {
        let pc = PC(Self.book)
        pc.isFullScreen = true
        try streaming(from: pc) { app, _ in
            Self.spin(1)
            XCTAssertEqual(pc.log, ["look 3840x2160"])
            XCTAssertTrue(app.pictureLive)
            pc.isFullScreen = false
            app.screensChanged(after: 0.01)
            Self.wait { pc.log.count >= 4 }
            XCTAssertEqual(pc.log.last, "open 3840x2160")
        }
    }

    /// Set on the PC, it is what somebody there wants.
    func testASizeSetOnThePCIsNotOverridden() throws {
        let pc = PC(Self.monitor)
        try streaming(from: pc) { app, agent in
            pc.size = CGSize(width: 1920, height: 1080)
            agent.refreshDisplays()
            Self.spin(0.3)
            app.recoverMedia(host: "::1", agent: agent)   // as `checkDisplay` does
            Self.wait { pc.log.contains("open 1920x1080") }
            app.pictureLive = true
            Self.spin(1.2)
            XCTAssertEqual(app.streamDisplay, Self.display(1920, 1080))
            XCTAssertFalse(pc.log.contains { $0.hasPrefix("canvas") }, "\(pc.log)")
        }
    }

    func testAMoveWhileThePCIsAskedIsNotForgotten() throws {
        let pc = PC(Self.book)
        pc.holds = "canvasLook"
        pc.offers = { $0 == Self.monitor ? $0 : Self.book }
        try streaming(from: pc, wanting: CGSize(width: 4096, height: 1600)) { app, _ in
            Self.wait { (app.canvasChange != nil) }
            app.canvasesWanted = { _, _ in [Self.monitor] }
            app.screensChanged(after: 0.01)
            Self.spin(0.1)
            pc.holds = nil
            Self.wait { pc.log.last == "open 3840x2160" }
            XCTAssertEqual(pc.log, ["look 4096x1600", "look 3840x2160", "canvas 3840x2160", "open 3840x2160"])
        }
    }

    /// The stream ends by itself while the PC is only being asked: it is
    /// opened again as ever, and the PC asked again once it is back.
    func testAStreamThatEndsWhileThePCIsAskedComesBack() throws {
        for lost in [false, true] {
            let pc = PC(Self.book)
            pc.holds = "canvasLook"
            try streaming(from: pc) { app, agent in
                let session = AppWindow.unshownSession()
                app.wire(session, host: "::1", agent: agent)
                Self.wait { app.canvasChange != nil }
                XCTAssertNotNil(app.canvasChange, "precondition")
                if lost { session.onLiveness?(.lost) } else { session.onPhase?(.failed("the PC ended the stream")) }
                pc.holds = nil
                Self.wait { pc.log.contains { $0.hasPrefix("open") } }
                XCTAssertEqual(Array(pc.log.prefix(2)), ["look 3840x2160", "open 3024x1964"], "lost: \(lost)")
                app.pictureLive = false
                app.pictureLive = true
                Self.wait { pc.log.last == "open 3840x2160" }
                XCTAssertEqual(pc.log.last, "open 3840x2160", "\(pc.log)")
            }
        }
    }

    /// The connection goes before the PC has changed anything: the size is
    /// not one the display has had.
    func testASizeThePCNeverGotToIsAskedForAgain() throws {
        let pc = PC(Self.book)
        pc.hangsUp = true
        try streaming(from: pc) { app, agent in
            Self.wait { pc.log.last == "canvas 3840x2160" }
            Self.wait { !agent.isConnected }
            Self.wait { agent.isConnected && app.canvasChange == nil }
            XCTAssertTrue(agent.isConnected)
            // Another size, for want of `onReconnected`, which has the same asked for again.
            app.canvasesWanted = { _, _ in [CGSize(width: 3840, height: 2150)] }
            pc.offers = { _ in Self.monitor }
            app.pictureLive = false
            app.pictureLive = true
            Self.wait { pc.log.last == "open 3840x2160" }
            XCTAssertEqual(pc.log.last, "open 3840x2160", "\(pc.log)")
        }
    }

    /// It loses the connection each time it is to change its display.
    func testAPCThatCannotChangeItsDisplayIsNotAskedForEver() throws {
        let pc = PC(Self.book)
        try streaming(from: pc) { app, agent in
            pc.hangsUp = true
            // As `onReconnected` does.
            var asks = 0
            pc.offers = { _ in Self.monitor }
            app.canvasesWanted = { _, _ in [CGSize(width: 3840, height: 2160 - asks)] }
            for round in 1...2 {
                Self.wait { pc.log.filter { $0.hasPrefix("canvas") }.count == round }
                Self.wait { !agent.isConnected }
                Self.wait { agent.isConnected && app.canvasChange == nil }
                asks += 1
                pc.hangsUp = true
                app.pictureLive = false
                app.pictureLive = true
            }
            Self.wait { pc.log.filter { $0.hasPrefix("look") }.count == 3 }
            Self.spin(1)
            XCTAssertEqual(pc.log.filter { $0.hasPrefix("canvas") }.count, 2, "\(pc.log)")
        }
    }

    /// The picture stalls as the PC is asked, and comes back.
    func testAStallWhileThePCIsAskedOnlyPutsItOff() throws {
        let pc = PC(Self.book)
        pc.holds = "canvasLook"
        try streaming(from: pc) { app, _ in
            Self.wait { app.canvasChange != nil }
            app.pictureLive = false      // `.stalled`
            pc.holds = nil
            Self.wait { app.canvasChange == nil }
            app.pictureLive = true       // `.live`
            Self.wait { pc.log.last == "open 3840x2160" }
            XCTAssertEqual(pc.log.last, "open 3840x2160", "\(pc.log)")
        }
    }

    /// Settings changed as the display was: not a stream at the old size on
    /// the new display, with another restart after it.
    func testARestartMeanwhileWaitsForTheNewSize() throws {
        let pc = PC(Self.book)
        pc.holds = "canvas"
        try streaming(from: pc) { app, agent in
            Self.wait { pc.log.contains { $0.hasPrefix("canvas") } }
            app.recoverMedia(host: "::1", agent: agent)
            pc.holds = nil
            Self.wait { pc.log.contains { $0.hasPrefix("open") } }
            XCTAssertEqual(pc.log, ["look 3840x2160", "canvas 3840x2160", "open 3840x2160"])
        }
    }

    /// The picture is not taken away under a mouse button that is held: not
    /// from a click made before the PC was asked, nor from one as it answers.
    func testNothingIsChangedUnderAHeldMouseButton() throws {
        var buttons = 1
        let pc = PC(Self.book)
        pc.holds = "canvasLook"
        try streaming(from: pc) { app, _ in
            app.buttonsPressedNow = { buttons }
            Self.spin(1.2)
            XCTAssertEqual(pc.log, [], "held as it would be asked")
            buttons = 0
            Self.wait { app.canvasChange != nil }
            buttons = 1
            pc.holds = nil
            Self.wait { app.canvasChange == nil }
            Self.spin(1.2)
            XCTAssertEqual(pc.log, ["look 3840x2160"], "held as it answers")
            XCTAssertTrue(app.pictureLive)
            buttons = 0
            Self.wait { pc.log.last == "open 3840x2160" }
            XCTAssertEqual(pc.log, ["look 3840x2160", "look 3840x2160", "canvas 3840x2160", "open 3840x2160"])
        }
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
