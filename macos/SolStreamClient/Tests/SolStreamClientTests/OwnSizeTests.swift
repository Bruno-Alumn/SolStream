import AppKit
import CryptoKit
import XCTest
@testable import AgentChannel
@testable import MediaSession
@testable import SolStreamClient
@testable import InputCapture
@testable import VideoDecoder

extension AppWindow {
    /// A window on a PC that is not there: never connected, and never shown.
    static func unshownSession() -> StreamSession {
        let keys = MediaKeys(hostToClient: SymmetricKey(size: .bits256),
                             clientToHost: SymmetricKey(size: .bits256),
                             fixedHostToClient: Data(count: 6), fixedClientToHost: Data(count: 6),
                             sessionId: 1, hostAuth: Data(), clientAuth: Data())
        return StreamSession(host: "::1", config: StreamConfig(audio: false),
                             session: .init(keys: keys, port: 9, streaming: false,
                                            message: nil))
    }

    static func unshown(size: CGSize = CGSize(width: 800, height: 600),
                        agent: AgentConnection = AgentConnection(host: "::1", port: 9),
                        neighbours: [CGRect] = []) -> AppWindow {
        return AppWindow(
            session: unshownSession(), agent: agent,
            remote: RemoteWindow(id: 1, pid: 1, title: "A", className: "A", x: 0, y: 0,
                                 width: Int(size.width), height: Int(size.height),
                                 isOccluded: false, occludedBy: nil, captionInset: 0),
            display: RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 0, y: 0,
                                   width: 3600, height: 2338, isPrimary: true, isCaptured: true),
            tile: CGRect(origin: .zero, size: size), neighbours: { neighbours })
    }
}

/// An app that does not answer the PC just as it is placed: a game loading, a
/// heavy app starting.
final class SlowToAnswerTests: XCTestCase {
    private var delays: [TimeInterval] = []
    private var settleDelay: TimeInterval = 0

    /// The PC here asks for no token, which a Mac that has one for its
    /// address does not take.
    private var store: TemporaryPairings?

    override func setUpWithError() throws {
        store = try TemporaryPairings()
        delays = AppWindow.placementRetryDelays
        AppWindow.placementRetryDelays = [0.05, 0.05, 0.05, 0.05]
        // The look taken at every window as it opens asks once more, and on a
        // busy Mac in the middle of what is counted here.
        settleDelay = AppWindow.settleDelay
        AppWindow.settleDelay = 1000
    }

    override func tearDown() {
        AppWindow.placementRetryDelays = delays
        AppWindow.settleDelay = settleDelay
        store = nil
    }

    /// What the PC was asked, in order, by a window placed on one that
    /// answers `place` and `lock` as told, by how many of each came before.
    /// - Parameter then: done after `seconds`, and given as long again. Longer
    ///   both times while the PC is still being asked: on a busy Mac the tries,
    ///   a twentieth of a second apart, took more than their time.
    private func asked(for seconds: TimeInterval, place: @escaping (Int) -> Bool,
                       lock: @escaping (Int) -> Bool,
                       then: ((AppWindow) -> Void)? = nil) throws -> [String] {
        _ = NSApplication.shared
        let gate = NSLock()
        var seen: [String] = []
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            while let request = ScriptedHost.json(connection.readLine(timeout: 10)) {
                let command = request["cmd"] as? String ?? ""
                guard command == "place" || command == "lock" else {
                    connection.send(#"{"type":"\#(command)","ok":true}"#)
                    continue
                }
                gate.lock()
                let before = seen.filter { $0 == command }.count
                seen.append(command)
                gate.unlock()
                if command == "lock" {
                    connection.send(#"{"type":"locked","ok":\#(lock(before)),"on":true}"#)
                } else {
                    connection.send(#"{"type":"placed","ok":\#(place(before)),"x":0,"y":0,"w":800,"h":600}"#)
                }
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        agent.connect()
        func spin(until ready: () -> Bool, _ seconds: TimeInterval) {
            let end = Date().addingTimeInterval(seconds)
            while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        spin(until: { agent.isConnected }, 5)
        XCTAssertTrue(agent.isConnected)
        let window = AppWindow.unshown(agent: agent)
        func settle() {
            spin(until: { false }, seconds)
            var count = -1, since = Date()
            spin(until: {
                gate.lock()
                defer { gate.unlock() }
                if seen.count != count { (count, since) = (seen.count, Date()) }
                return Date().timeIntervalSince(since) > 1
            }, 20)
        }
        window.placeAndLock()
        settle()
        if let then {
            gate.lock()
            seen.append("then")
            gate.unlock()
            then(window)
            settle()
        }
        gate.lock()
        defer { gate.unlock() }
        return seen
    }

    /// It stayed on the PC's monitor, and bare desktop was streamed.
    func testAWindowThatDidNotAnswerIsPlacedAndHeldOnceItDoes() throws {
        let seen = try asked(for: 0.9, place: { $0 >= 2 }, lock: { $0 >= 1 })
        XCTAssertEqual(seen, ["place", "lock", "place", "place", "lock"])
    }

    /// Placed by the time it is asked, but not when it was to be held.
    func testAWindowThatWasNotHeldIsHeldLater() throws {
        let seen = try asked(for: 0.9, place: { _ in true }, lock: { $0 >= 1 })
        XCTAssertEqual(seen, ["place", "lock", "place", "lock"])
    }

    /// The connection came back while the next try was half a minute off.
    func testComingBackStartsTheTriesAgain() throws {
        AppWindow.placementRetryDelays = [0.05, 5, 5, 5]
        let seen = try asked(for: 0.4, place: { _ in false }, lock: { _ in false },
                             then: { $0.reassertOnHost() })
        let after = seen.drop { $0 != "then" }.filter { $0 == "place" }.count
        XCTAssertEqual(after, 2, "\(seen)")
    }

    /// The last try held the window: the next trouble has all of them again.
    func testAWindowHeldAtLastIsAskedForAgainNextTime() throws {
        let seen = try asked(for: 0.6, place: { (2...4).contains($0) }, lock: { $0 >= 3 },
                             then: { $0.placeAgain() })
        let before = seen.prefix { $0 != "then" }
        XCTAssertEqual(before.last, "lock", "\(seen)")
        let after = seen.drop { $0 != "then" }.filter { $0 == "place" }.count
        XCTAssertEqual(after, 5, "\(seen)")
    }

    /// One that never does is not asked for ever.
    func testAWindowThatNeverAnswersIsLeftInTheEnd() throws {
        let places = try asked(for: 0.9, place: { _ in false }, lock: { _ in false })
        XCTAssertEqual(places.filter { $0 == "place" }.count, 5)
        let locks = try asked(for: 0.9, place: { _ in true }, lock: { _ in false })
        XCTAssertEqual(locks.filter { $0 == "lock" }.count, 5)
    }
}

/// An app with a fixed size that gives its window another: "Show details",
/// a sign-in window that becomes the main one.
final class OwnSizeTests: XCTestCase {
    /// A sign-in window of one size, or an app with a maximum, that then has
    /// none: the window may grow again. It kept the old size as its maximum.
    func testALimitTheAppDropsIsDropped() throws {
        func placement(resizable: Bool = true, maximum: CGSize = .zero) -> AgentConnection.Placement {
            .init(frame: CGRect(x: 0, y: 0, width: 400, height: 300), minimumSize: .zero,
                  maximumSize: maximum, isResizable: resizable, resizeBorder: 0, missed: 0)
        }
        let shown = CGRect(x: 0, y: 0, width: 400, height: 300)
        for first in [placement(resizable: false), placement(maximum: CGSize(width: 500, height: 400))] {
            let window = AppWindow.unshown()
            let mac = try XCTUnwrap(window.window)
            window.applySizeLimits(first, achieved: shown, scale: 1)
            XCTAssertLessThan(mac.contentMaxSize.width, 1000)
            window.applySizeLimits(placement(), achieved: shown, scale: 1)
            XCTAssertGreaterThan(mac.contentMaxSize.width, 100_000)
            XCTAssertGreaterThan(mac.contentMaxSize.height, 100_000)
            XCTAssertTrue(mac.styleMask.contains(.resizable))
        }
        // Limited across only: down it is not the screen's height either.
        let window = AppWindow.unshown()
        window.applySizeLimits(placement(maximum: CGSize(width: 500, height: 0)), achieved: shown, scale: 1)
        XCTAssertEqual(window.window?.contentMaxSize.width, 500)
        XCTAssertGreaterThan(window.window?.contentMaxSize.height ?? 0, 100_000)
    }

    /// A dialog of one size, taller than the Mac's screen: all of it is shown,
    /// smaller, with its buttons on the screen. It was held at the screen's
    /// height, given its own, and hung off the bottom.
    func testAFixedWindowTallerThanTheScreenIsShownWhole() throws {
        let window = AppWindow.unshown()
        let mac = try XCTUnwrap(window.window)
        let visible = try XCTUnwrap(mac.screen ?? NSScreen.main).visibleFrame
        let shown = CGRect(x: 0, y: 0, width: 900, height: (visible.height * 1.5).rounded())
        let placement = AgentConnection.Placement(frame: shown, minimumSize: .zero, maximumSize: .zero,
                                                  isResizable: false, resizeBorder: 0, missed: 0)
        window.lastPlacement = placement
        window.applySizeLimits(placement, achieved: shown, scale: 1)
        window.matchWindow(to: shown, scale: 1, room: CGRect(x: 0, y: 0, width: 3600, height: 2338))
        let content = try XCTUnwrap(mac.contentView).bounds.size
        XCTAssertLessThanOrEqual(mac.frame.height, visible.height + 1)
        XCTAssertGreaterThan(mac.frame.height, visible.height - 3, "no smaller than it takes")
        XCTAssertEqual(content.width / content.height, shown.width / shown.height, accuracy: 0.01)
        XCTAssertEqual(mac.contentMaxSize, content, "held at the size it was given")
        XCTAssertGreaterThanOrEqual(mac.frame.minY, visible.minY - 1)
        // One that fits is shown as it is.
        XCTAssertEqual(AppWindow.wholeScale(2, pixels: CGSize(width: 800, height: 600),
                                            room: CGSize(width: 1500, height: 900)), 2)
        window.close()
    }

    /// Zoomed on a screen larger than the PC's, a window whose app took just
    /// the size it was asked for stays as it is. Rounded up on the way there
    /// and back, it grew by a point each time, past the edge of the screen.
    /// Nor does an app that can be resized but came back bigger than the
    /// window: its smallest size is more than the Mac's screen has room for.
    func testAnAppThatWillNotGoSmallerIsShownWhole() throws {
        let window = AppWindow.unshown()
        let mac = try XCTUnwrap(window.window)
        let visible = try XCTUnwrap(mac.screen ?? NSScreen.main).visibleFrame
        let shown = CGRect(x: 0, y: 0, width: 900, height: (visible.height * 1.5).rounded())
        let placement = AgentConnection.Placement(frame: shown, minimumSize: shown.size, maximumSize: .zero,
                                                  isResizable: true, resizeBorder: 0, missed: 0)
        window.lastPlacement = placement
        // Low on the screen, but whole: what it grows by goes up.
        mac.setContentSize(NSSize(width: 400, height: 300))
        mac.setFrameOrigin(NSPoint(x: visible.minX + 50, y: visible.minY + 10))
        var first: NSSize?
        for _ in 0..<4 {
            window.applySizeLimits(placement, achieved: shown, scale: 1)
            window.matchWindow(to: shown, scale: 1, room: CGRect(x: 0, y: 0, width: 3600, height: 2338))
            let content = try XCTUnwrap(mac.contentView).bounds.size
            XCTAssertEqual(content, first ?? content, "another size at every answer")
            first = content
            XCTAssertEqual(content.width / content.height, shown.width / shown.height, accuracy: 0.01)
            XCTAssertLessThanOrEqual(mac.contentMinSize.width, content.width)
            XCTAssertLessThanOrEqual(mac.contentMinSize.height, content.height)
            XCTAssertTrue(visible.insetBy(dx: -1, dy: -1).contains(mac.frame), "\(mac.frame) in \(visible)")
        }

        window.lastPlacement = AgentConnection.Placement(
            frame: shown, minimumSize: .zero, maximumSize: .zero, isResizable: true, resizeBorder: 0, missed: 0)
        // One hung over the edge by hand stays there as it grows.
        mac.setContentSize(NSSize(width: 400, height: 300))
        mac.setFrameOrigin(NSPoint(x: visible.maxX - 100, y: visible.midY))
        let left = mac.frame.minX
        window.matchWindow(to: CGRect(x: 0, y: 0, width: 420, height: 320), scale: 1,
                           room: CGRect(x: 0, y: 0, width: 3600, height: 2338))
        XCTAssertEqual(mac.contentView?.bounds.size, NSSize(width: 420, height: 320))
        XCTAssertEqual(mac.frame.minX, left)

        // And one made taller than the screen has room for keeps its size.
        let tall = NSSize(width: 400, height: visible.height + 40)
        mac.setContentSize(tall)
        window.matchWindow(to: CGRect(origin: .zero, size: CGSize(width: 400, height: tall.height - 12)),
                           scale: 1, room: CGRect(x: 0, y: 0, width: 3600, height: 2338))
        XCTAssertEqual(mac.contentView?.bounds.size, NSSize(width: 400, height: tall.height - 12))
        window.close()
    }

    /// And what is asked of the PC next is what it is shown at: asked at the
    /// screen's own scale, the app and the window got narrower every time.
    func testAnAppShownSmallerKeepsItsWidth() throws {
        _ = NSApplication.shared
        let store = try TemporaryPairings()
        let settle = AppWindow.settleDelay
        AppWindow.settleDelay = 1000
        defer { AppWindow.settleDelay = settle; withExtendedLifetime(store) {} }
        let screen = try XCTUnwrap(NSScreen.main)
        let scale = AppWindow.pixelsPerPoint(backing: screen.backingScaleFactor, isVirtual: true)
        let least = min(2338, Int(screen.visibleFrame.height * scale * 1.2))
        let gate = NSLock()
        var answered = 0
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            while let request = ScriptedHost.json(connection.readLine(timeout: 10)) {
                let command = request["cmd"] as? String ?? ""
                guard command == "place" else {
                    connection.send(#"{"type":"\#(command == "lock" ? "locked" : command)","ok":true,"on":true}"#)
                    continue
                }
                let width = max(request["w"] as? Int ?? 0, 400), height = max(request["h"] as? Int ?? 0, least)
                connection.send(#"{"type":"placed","ok":true,"x":0,"y":0,"w":\#(width),"h":\#(height),"minW":400,"minH":\#(least),"resizable":true}"#)
                gate.withLock { answered += 1 }
            }
        }
        let port = try host.start()
        defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port)
        defer { agent.disconnect() }
        agent.connect()
        func spin(_ seconds: TimeInterval, until ready: () -> Bool = { false }) {
            let end = Date().addingTimeInterval(seconds)
            while !ready(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        spin(5) { agent.isConnected }
        for neighbours in [[], [CGRect(x: 2600, y: 0, width: 800, height: 600)]] as [[CGRect]] {
            let window = AppWindow.unshown(agent: agent, neighbours: neighbours)
            let mac = try XCTUnwrap(window.window)
            let view = try XCTUnwrap(mac.contentView)
            func place(_ ask: () -> Void) {
                let before = gate.withLock { answered }
                ask()
                spin(5) { gate.withLock { answered } > before }
                spin(0.15)
            }
            place { window.placeAndLock() }
            for width in [800, 700, 701, 713] as [CGFloat] {
                mac.setContentSize(NSSize(width: width, height: view.bounds.height))
                spin(0.5)
                place { window.placeAgain() }
                let first = view.bounds.size
                XCTAssertEqual(first.width, width, accuracy: 1, "as wide as it was dragged")
                for _ in 0..<3 { place { window.placeAgain() } }
                XCTAssertEqual(view.bounds.size, first, "another size at every answer")
            }
            window.close()
        }
    }

    /// VoiceOver is told what the picture is, and still reaches its card.
    func testVoiceOverIsToldWhatThePictureIs() throws {
        let window = AppWindow.unshown()
        defer { window.close() }
        let view = try XCTUnwrap(window.window?.contentView)
        XCTAssertTrue(view.isAccessibilityElement())
        XCTAssertEqual(view.accessibilityRole(), .group)
        XCTAssertEqual(view.accessibilityLabel(), "A on the PC")
        window.hostTitleChanged("B")
        XCTAssertEqual(view.accessibilityLabel(), "B on the PC")
        (view as? MetalView)?.describe("")
        XCTAssertEqual(view.accessibilityLabel(), "Picture from the PC")
        // The card inside it is still reached.
        let card = try XCTUnwrap(view as? MetalView)
        card.onRetry = {}
        card.setError("Lost", detail: "Gone.")
        func named(_ name: String, in element: Any, depth: Int = 0) -> Bool {
            guard depth < 12, let element = element as? NSAccessibilityProtocol else { return false }
            return element.accessibilityTitle() == name || element.accessibilityLabel() == name
                || (element.accessibilityChildren() ?? []).contains { named(name, in: $0, depth: depth + 1) }
        }
        XCTAssertTrue(named("Try Again", in: view))
    }

    func testAnEnlargedWindowKeepsItsSize() throws {
        let room = CGRect(x: 0, y: 0, width: 1024, height: 576)
        for size in [CGSize(width: 1201, height: 675), CGSize(width: 1183, height: 641),
                     CGSize(width: 1100, height: 607)] {
            let window = AppWindow.unshown()
            let mac = try XCTUnwrap(window.window)
            mac.contentMinSize = NSSize(width: 1, height: 1)
            mac.setContentSize(size)
            let scale = AppWindow.fittedScale(1, size: size, room: room.size, fills: true)
            XCTAssertLessThan(scale, 1)
            for _ in 0..<5 {
                let now = try XCTUnwrap(mac.contentView).bounds.size
                window.matchWindow(to: CGRect(x: 0, y: 0, width: min((now.width * scale).rounded(), 1024),
                                              height: min((now.height * scale).rounded(), 576)),
                                   scale: scale, room: room)
            }
            XCTAssertEqual(mac.contentView?.bounds.size, size)
            window.close()
        }
    }

    /// A window and a dialog both offer the input method its own keys, and the
    /// stream tells its windows of a PC that let go of everything.
    func testTheInputMethodAndALettingGoAreWiredUp() throws {
        let parent = AppWindow.unshown()
        let dialog = OwnedWindow(
            session: AppWindow.unshownSession(), agent: AgentConnection(host: "::1", port: 9),
            opened: OpenedWindow(id: 2, parent: 1, pid: 1, owned: true, x: 0, y: 0, width: 400,
                                 height: 300, title: "Save As"),
            display: RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 0, y: 0,
                                   width: 3600, height: 2338, isPrimary: true, isCaptured: true),
            parent: parent)
        func picture(in view: NSView?) -> MetalView? {
            (view as? MetalView) ?? view?.subviews.lazy.compactMap(picture).first
        }
        let key = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .control, timestamp: 0, windowNumber: 0,
            context: nil, characters: "\u{b}", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 0x28))
        for (window, capture) in [(parent.window, parent.inputCapture), (dialog.window, dialog.inputCapture)] {
            let view = try XCTUnwrap(picture(in: window?.contentView))
            view.offersKey = { _ in true }
            view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0),
                               replacementRange: NSRange(location: NSNotFound, length: 0))
            XCTAssertTrue(try XCTUnwrap(capture?.inputMethodConverts)(key))
        }
        let session = AppWindow.unshownSession()
        AppDelegate().wire(session, host: "::1", agent: AgentConnection(host: "::1", port: 9))
        XCTAssertNotNil(session.onHostLetGo)
        parent.close()
    }

    /// Beside another window this one stops at its edge; in full screen it is
    /// over it, and may have the whole display. The app's own maximum stays.
    func testRoomBesideANeighbourIsNoLimitInFullScreen() throws {
        let screen = try XCTUnwrap(NSScreen.main)
        let scale = AppWindow.pixelsPerPoint(backing: screen.backingScaleFactor, isVirtual: true)
        for (own, expected) in [(CGFloat(0), CGFloat(100_000)), (2500 * scale, 2500)] {
            let window = AppWindow.unshown(neighbours: [CGRect(x: 1200, y: 0, width: 800, height: 600)])
            let mac = try XCTUnwrap(window.window)
            let shown = CGRect(x: 0, y: 0, width: 800, height: 600)
            let placement = AgentConnection.Placement(
                frame: shown, minimumSize: .zero, maximumSize: CGSize(width: own, height: 0),
                isResizable: true, resizeBorder: 0, missed: 0)
            window.lastPlacement = placement
            window.applySizeLimits(placement, achieved: shown, scale: 1)
            XCTAssertLessThan(mac.contentMaxSize.width, 1300)
            window.windowWillEnterFullScreen(Notification(name: NSWindow.willEnterFullScreenNotification))
            XCTAssertGreaterThanOrEqual(mac.contentMaxSize.width, expected)
            if own > 0 { XCTAssertEqual(mac.contentMaxSize.width, expected) }
            // Out again, or never in: held to its room as before.
            window.windowDidFailToEnterFullScreen(mac)
            XCTAssertLessThan(mac.contentMaxSize.width, 1300)
            // Its app now of one size, it is held to that and not to its room:
            // let go of to follow the app into full screen, it stays so.
            let fixed = AgentConnection.Placement(frame: shown, minimumSize: .zero, maximumSize: .zero,
                                                  isResizable: false, resizeBorder: 0, missed: 0)
            window.lastPlacement = fixed
            window.applySizeLimits(fixed, achieved: shown, scale: 1)
            AppWindow.liftPin(on: mac)
            window.windowWillEnterFullScreen(Notification(name: NSWindow.willEnterFullScreenNotification))
            XCTAssertTrue(mac.styleMask.contains(.resizable))
            window.close()
        }
    }

    /// A Korean syllable still being composed is typed as another app comes
    /// forward, from a window or a dialog of it; half a word of another
    /// language is dropped. So is the syllable when the keyboard only goes to
    /// another window here: a dialog that opened on the PC would get it.
    func testASyllableIsTypedAsAnotherAppTakesTheKeyboard() throws {
        let parent = AppWindow.unshown()
        let dialog = OwnedWindow(
            session: AppWindow.unshownSession(), agent: AgentConnection(host: "::1", port: 9),
            opened: OpenedWindow(id: 2, parent: 1, pid: 1, owned: true, x: 0, y: 0, width: 400,
                                 height: 300, title: "Save As"),
            display: RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 0, y: 0,
                                   width: 3600, height: 2338, isPrimary: true, isCaptured: true),
            parent: parent)
        let resigned = Notification(name: NSWindow.didResignKeyNotification)
        for (window, capture, resign) in [
            (parent.window, parent.inputCapture, { parent.windowDidResignKey(resigned) }),
            (dialog.window, dialog.inputCapture, { dialog.windowDidResignKey(resigned) }),
        ] {
            let view = try XCTUnwrap(window?.contentView as? MetalView)
            let capture = try XCTUnwrap(capture)
            var texts: [Data] = []
            capture.onInput = { if $0.first == SMTInput.Kind.text.rawValue { texts.append($0) } }
            capture.modifierFlagsNow = { [] }
            capture.inputMethodIsSelected = { true }
            for (korean, leaving) in [(true, true), (true, false), (false, true)] {
                capture.inputMethodIsKorean = { korean }
                capture.enableCapture()
                view.setMarkedText("한", selectedRange: NSRange(location: 1, length: 0),
                                   replacementRange: NSRange(location: NSNotFound, length: 0))
                if leaving { parent.appIsLeaving(); dialog.appIsLeaving() }
                resign()
                XCTAssertFalse(view.hasMarkedText())
                XCTAssertEqual(texts, SMTInput.text("한"), "korean: \(korean), leaving: \(leaving)")
            }
        }
    }

    /// The error card taken down because pictures came back gives the window
    /// its input back too.
    func testInputComesBackWithThePictures() throws {
        let window = AppWindow.unshown()
        let capture = try XCTUnwrap(window.inputCapture)
        capture.acceptsInput = { true }
        capture.modifierFlagsNow = { [] }
        capture.enableCapture()
        defer { capture.disableCapture() }
        window.setError("Lost the stream")
        XCTAssertFalse(capture.takesEditCommands)
        window.hideStatus()
        XCTAssertTrue(capture.takesEditCommands)
    }

    /// What an input method composes shows in a dialog too, until it settles.
    func testADialogShowsWhatIsBeingComposed() throws {
        let parent = AppWindow.unshown()
        let screen = RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 0, y: 0,
                                   width: 3600, height: 2338, isPrimary: true, isCaptured: true)
        let dialog = OwnedWindow(
            session: AppWindow.unshownSession(), agent: AgentConnection(host: "::1", port: 9),
            opened: OpenedWindow(id: 2, parent: 1, pid: 1, owned: true, x: 0, y: 0, width: 400,
                                 height: 300, title: "Save As"),
            display: screen, parent: parent)
        let view = try XCTUnwrap(dialog.window?.contentView as? MetalView)
        view.setMarkedText("にほん", selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(dialog.compositionNote.isHidden)
        XCTAssertEqual(dialog.compositionNote.text, "にほん")
        view.dropComposition()
        let end = Date().addingTimeInterval(10)
        while !dialog.compositionNote.isHidden, Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(dialog.compositionNote.isHidden)
    }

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

/// The card over a window until the PC has put the app in its place.
final class OpeningCardTests: XCTestCase {
    /// The first pictures show the app where it was on the PC, not yet moved.
    func testAPictureDoesNotTakeTheCardDownBeforeTheAppIsPlaced() throws {
        _ = NSApplication.shared
        let window = AppWindow.unshown()
        defer { window.close() }
        let view = try XCTUnwrap(window.metalView)
        // `AppWindow.unshown()` is occluded, so covered drawing commits each
        // fresh frame to Metal and genuinely exercises the `!holdsStatus` guard.
        view.setDrawingPaused(true, covered: true)
        func drawOneFrame() throws {
            var frame: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:],
                                 kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &frame)
            let before = view.coveredDraws
            view.displayFrame(try XCTUnwrap(frame))
            let limit = Date() + 2
            while view.coveredDraws == before, Date() < limit { RunLoop.main.run(until: Date() + 0.02) }
            XCTAssertGreaterThan(view.coveredDraws, before, "frame was not drawn")
        }

        window.setStatus("Connecting")
        XCTAssertTrue(view.holdsStatus)
        try drawOneFrame()
        XCTAssertTrue(view.isShowingBusyStatus, "a picture took it down")
        window.hideStatus()
        try drawOneFrame()
        XCTAssertTrue(view.isShowingBusyStatus)

        // No PC is there to answer, which settles it too.
        window.placeAndLock()
        let end = Date() + 10
        while view.isShowingBusyStatus, Date() < end { RunLoop.main.run(until: Date() + 0.02) }
        XCTAssertFalse(view.isShowingBusyStatus)
        XCTAssertTrue(window.isPlaced)
        XCTAssertFalse(view.holdsStatus)

        // From then on a drawn picture is enough.
        window.setStatus("Reconnecting\u{2026}")
        XCTAssertTrue(view.isShowingBusyStatus)
        try drawOneFrame()
        XCTAssertFalse(view.isShowingBusyStatus)
    }

    /// A dialog closes when the PC says it is gone, not when it says nothing.
    func testADialogOutlivesAnUnansweredLook() {
        func status(alive: Bool = true, visible: Bool = true,
                    minimized: Bool = false) -> RemoteWindowStatus {
            var status = RemoteWindowStatus(isAlive: alive, isOccluded: false, occludedBy: nil)
            status.isVisible = visible
            status.isMinimized = minimized
            return status
        }
        XCTAssertFalse(OwnedWindow.hasGone(nil))
        XCTAssertFalse(OwnedWindow.hasGone(status()))
        XCTAssertTrue(OwnedWindow.hasGone(status(alive: false)))
        XCTAssertTrue(OwnedWindow.hasGone(status(visible: false)))
        XCTAssertTrue(OwnedWindow.hasGone(status(minimized: true)))
    }
}
