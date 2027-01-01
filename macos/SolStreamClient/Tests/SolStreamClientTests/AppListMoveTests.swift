import AppKit
import Network
import XCTest
import SolStreamLogging
@testable import AgentChannel
@testable import MediaSession
@testable import SolStreamClient

/// The app list following its PC to another address, in the app itself: a
/// stream is lost at `::1`, where nothing listens any more, and left for the
/// list, and the PC is at 127.0.0.1 now. Its connection and its hosts are real
/// ones on loopback. What is stood in for is the network it is looked for on,
/// the knock at an address, and putting the list on screen: no window is shown.
///
/// The app reads the standard defaults on the way (StreamSettings, WakeOnLAN),
/// so these run with the tests that share them.
final class AppListMoveTests: XCTestCase {
    private var folder: URL!
    private var suite: String!
    private var app: AppDelegate!
    private var agent: AgentConnection!
    private var port: UInt16 = 0
    private var hosts: [ScriptedHost] = []
    private var network: SearchedNetwork!
    /// Every list put on screen, and whether it was to keep quiet.
    private var shown: [(list: AppPicker, quietly: Bool)] = []

    private static let token = "00112233445566778899aabbccddeeff"
    private static let old = "::1", new = "127.0.0.1"

    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = NSApplication.shared
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("solstream-list-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        TokenStore.directoryOverride = folder
        TokenStore.namesDefaults = try XCTUnwrap(
            UserDefaults(suiteName: folder.appendingPathComponent("names").path))
        suite = folder.appendingPathComponent("defaults").path
        AgentConnection.clientIDDefaultsOverride = try XCTUnwrap(UserDefaults(suiteName: suite))
        network = SearchedNetwork()
        shown = []
        app = AppDelegate()
        app.showList = { [unowned self] in shown.append(($0, $1)) }
        app.isInUse = { _ in false }
        app.discover = { [network] in network!.discover($0) }
        app.reach = { [network] in network!.reach($0, $1) }
    }

    override func tearDown() {
        // First, so that nothing it was in the middle of is said to it.
        app = nil
        agent?.disconnect()
        agent = nil
        hosts.forEach { $0.stop() }
        hosts = []
        shown = []
        AgentConnection.clientIDDefaultsOverride = nil
        TokenStore.directoryOverride = nil
        TokenStore.namesDefaults = .solStream
        UserDefaults().removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    // MARK: - Where the list goes

    /// The search is over the connection there is, and an address where
    /// something answers is not yet where the PC is.
    func testTheListMovesOnlyOnceThePCHasProvedItself() throws {
        let proof = Held()
        try loseStream()
        try listen(on: Self.new) { _, connection in
            _ = connection.greetAndAuthenticate(token: Self.token, beforeAnswer: proof.wait)
        }
        network.there = [.init(name: "TEST-PC", address: Self.new)]
        app.showPicker(host: Self.old, reusing: agent)
        let list = try XCTUnwrap(app.picker)
        waitUntil("the PC is asked to prove itself") { proof.isReached }
        spin(0.3)
        XCTAssertTrue(app.picker === list, "moved before it had")
        XCTAssertEqual(app.pickerHost, Self.old)

        proof.release()
        waitUntil("the list has moved") { app.pickerHost == Self.new }
        XCTAssertFalse(app.picker === list)
        XCTAssertEqual(app.picker?.window.title, "TEST-PC")
        XCTAssertEqual(shown.count, 2)
        XCTAssertEqual(agent.hostName, Self.new, "the connection it had")
        XCTAssertEqual(TokenStore.token(for: Self.new), Self.token)
        XCTAssertNil(app.streamHost)
    }

    /// Connect pressed while the PC wakes: the list says it is waking, and
    /// lets the wake go once it answers.
    func testAWakeFromTheConnectWindowGoesOnInTheList() throws {
        let proof = Held()
        let host = ScriptedHost { _, connection in
            _ = connection.greetAndAuthenticate(token: Self.token, beforeAnswer: proof.wait)
        }
        port = try host.start(on: NWEndpoint.Host(Self.new))
        hosts.append(host)
        pair(at: Self.new)
        agent = AgentConnection(host: Self.new, port: port, token: Self.token)
        app.showPicker(host: Self.new, reusing: agent)
        let list = try XCTUnwrap(app.picker)
        weak var wake: WakeCall?
        app.goOnWaking({ let made = WakeCall([], send: { _ in true }); wake = made; return made }(),
                       mayBeWaking: true)
        XCTAssertEqual(list.statusText, "Waking TEST-PC… This can take up to a minute.")
        XCTAssertEqual(app.launchWake?.isRunning, true)
        XCTAssertNotNil(wake)

        agent.connect()
        waitUntil("the PC is asked to prove itself") { proof.isReached }
        proof.release()
        waitUntil("the wake is let go of") { wake == nil }
        XCTAssertEqual(app.launchWake?.isRunning, false)
        XCTAssertFalse(list.statusText.contains("Waking"))
    }

    /// The minute is up: a PC that refused is awake, and what the list says of
    /// that stays. One not heard from hasn't woken.
    func testAfterAMinuteThePCHasNotWokenUnlessItRefused() throws {
        let sent = Date().addingTimeInterval(-LaunchWake.wait)
        let call = { WakeCall([], again: [], clock: { sent }, send: { _ in true }) }
        // Nothing listens there, so it refuses.
        pair(at: Self.new)
        agent = AgentConnection(host: Self.new, port: 9, token: Self.token)
        app.showPicker(host: Self.new, reusing: agent)
        let refused = try XCTUnwrap(app.picker)
        app.goOnWaking(call(), mayBeWaking: true)
        agent.connect()
        waitUntil("refused") { refused.failureShown == .connection }
        let said = refused.statusText
        XCTAssertFalse(said.contains("woken"))
        spin(LaunchWake.retryEvery + 1)
        XCTAssertEqual(refused.statusText, said)
        agent.disconnect()

        app = AppDelegate()
        app.showList = { _, _ in }
        agent = AgentConnection(host: Self.new, port: 9, token: Self.token)
        app.showPicker(host: Self.new, reusing: agent)
        let silent = try XCTUnwrap(app.picker)
        app.goOnWaking(call(), mayBeWaking: true)
        waitUntil("says so") { silent.statusText == LaunchWake.notWoken("TEST-PC") }
    }

    /// A launcher clicked while the first try is still out leaves the wake be.
    func testALauncherTakesOverAWakeFromTheConnectWindow() throws {
        pair(at: Self.new)
        agent = AgentConnection(host: Self.new, port: 9, token: Self.token)
        app.showPicker(host: Self.new, reusing: agent)
        let list = try XCTUnwrap(app.picker)
        app.goOnWaking(WakeCall([], send: { _ in true }), mayBeWaking: true)
        let wake = app.launchWake
        app.reach(Self.new, toOpen: AppLink(host: Self.new, name: "Excel", path: "x"),
                  agent: agent, picker: list)
        XCTAssertTrue(app.launchWake === wake)
        XCTAssertEqual(wake?.isRunning, true)
        XCTAssertEqual(list.statusText,
                       "Waking TEST-PC to open Excel… This can take up to a minute.")
    }

    /// Windows opened and closed as the PC moved: at its new address it is
    /// asked for its Start Menu once, and the list there keeps what it says.
    func testAMovedListAsksForTheAppsOnce() throws {
        let seen = Observations()
        try moveWhileProving(during: { [agent] in
            agent?.onWindowsChanged?()
            agent?.onWindowsChanged?()
        }, after: { connection, channel in
            while let record = connection.readRecord(timeout: 60),
                  let plain = try? channel.openAsHost(record),
                  let command = ScriptedHost.json(String(decoding: plain, as: UTF8.self))?["cmd"]
                    as? String {
                seen.append("asked", command)
                connection.sendRecord(command == "windows" ? ScriptedHost.windows
                    : command == "apps" ? #"{"type":"apps","apps":[{"name":"Paint","path":"p.lnk"}]}"#
                    : command == "ping" ? #"{"type":"pong"}"# : #"{"type":"error","ok":false}"#,
                                      sealedBy: channel)
            }
        })
        waitUntil("the apps are known") { !app.pickerApps.isEmpty }
        spin(0.5)
        let asked = (seen.get("asked") as? [String] ?? []).filter { ["windows", "apps"].contains($0) }
        XCTAssertEqual(Array(asked.prefix(2)), ["windows", "apps"])
        XCTAssertEqual(asked.filter { $0 == "apps" }.count, 1, "\(asked)")
        XCTAssertEqual(app.pickerApps.map(\.name), ["Paint"])
    }

    /// Away from home nobody answers by name, and an address it is paired at does.
    func testThePCIsFoundAtAnotherAddressItIsPairedAt() throws {
        try loseStream()
        pair(at: Self.new)
        network.reachable = { $0 == Self.new }
        try listenForThePC(on: Self.new)
        app.showPicker(host: Self.old, reusing: agent)
        waitUntil("the list has moved") { app.pickerHost == Self.new }
    }

    /// A PC that has only restarted answers at all its addresses: the list
    /// stays at the one it had.
    func testTheOldAddressIsPreferredWhenItAnswers() throws {
        try loseStream()
        let new = try listenForThePC(on: Self.new)
        // Back where it was only once it is knocked for there.
        network.reachable = { [unowned self] address in
            DispatchQueue.main.sync {
                guard address == Self.old, network.asked == [Self.old] else { return false }
                network.there = []
                return (try? listenForThePC(on: Self.old)) != nil
            }
        }
        network.there = [.init(name: "TEST-PC", address: Self.new)]
        app.showPicker(host: Self.old, reusing: agent)
        let list = app.picker
        waitUntil("it is back") { agent.isSessionUp }
        spin(0.2)
        XCTAssertEqual(network.asked, [Self.old])
        XCTAssertEqual(new.connections, 0, "the other address was not needed")
        XCTAssertEqual(agent.hostName, Self.old)
        XCTAssertEqual(app.pickerHost, Self.old)
        XCTAssertTrue(app.picker === list)
    }

    /// Something else may answer at the old address, which is preferred once.
    func testTheOldAddressIsPreferredOnlyOnce() throws {
        try loseStream()
        try listenForThePC(on: Self.new)
        network.reachable = { $0 == Self.old }
        network.there = [.init(name: "TEST-PC", address: Self.new)]
        app.showPicker(host: Self.old, reusing: agent)
        waitUntil("the list has moved") { app.pickerHost == Self.new }
        XCTAssertEqual(network.asked, [Self.old])
        waitUntil("the next loss starts afresh") { !app.preferredOldAddress }
    }

    /// Another PC by the same name, at an address the lost one had once: the
    /// list stays, nobody is asked for a token, and it is not in the way of
    /// the right one, though it is the first to answer every time.
    func testSomethingElseThereLeavesTheListAndIsNotTriedAgain() throws {
        try loseStream()
        pair(at: Self.new)
        network.reachable = { $0 == Self.new }
        let there = try listen(on: Self.new) { index, connection in
            // And from the second knock on, the right one, by another way.
            guard index == 0 else {
                _ = connection.greetAndAuthenticate(token: Self.token)
                return
            }
            connection.send(#"{"type":"hello","version":2,"host":"TEST-PC","needsAuth":true,"#
                            + #""challenge":"\#(ScriptedHost.randomHex(32))","channelCrypto":2}"#)
            _ = connection.readLine(timeout: 5)
            connection.send(#"{"type":"auth","ok":false}"#)
            _ = connection.readLine(timeout: 5)
        }
        app.showPicker(host: Self.old, reusing: agent)
        let list = try XCTUnwrap(app.picker)
        waitUntil("it is ruled out") { agent.ruledOutAddresses == [Self.new] }
        waitUntil("the old address is gone back to") { agent.hostName == Self.old }
        spin(0.2)
        XCTAssertTrue(app.picker === list)
        XCTAssertEqual(app.pickerHost, Self.old)
        XCTAssertNil(list.window.attachedSheet)
        XCTAssertTrue(agent.willReconnect)
        XCTAssertEqual(there.connections, 1)

        let asked = network.asked.filter { $0 == Self.new }.count
        network.there = [.init(name: "TEST-PC", address: Self.new),
                         .init(name: "TEST-PC", address: "localhost")]
        waitUntil("the list has moved") { app.pickerHost == "localhost" }
        XCTAssertEqual(network.asked.filter { $0 == Self.new }.count, asked,
                       "knocked for where it is known not to be")
    }

    // MARK: - What goes with it

    /// A launcher clicked, or Try Again, as the PC is found: what was to be
    /// opened, and the search typed, are the new list's. It stays behind the
    /// app the person has turned to.
    func testWhatWasToBeOpenedAndTheSearchGoWithTheList() throws {
        try moveWhileProving(during: { [app] in
            let app = app!
            app.picker?.searchText = "note"
            app.pendingOpen = Self.notepad(at: Self.old)
            app.pendingWindow = .init(link: Self.notepad(at: Self.old), windowID: 7,
                                      windowClass: "Notepad", pid: 70)
            app.leftOpen = [.init(link: AppLink(host: Self.old, name: "Paint"), windowID: 8,
                                  windowClass: "Paint", pid: 80),
                            .init(link: nil, windowID: 9, windowClass: "Dialog", pid: 80)]
        })
        XCTAssertEqual(app.picker?.searchText, "note")
        XCTAssertEqual(app.pendingOpen, Self.notepad(at: Self.new))
        XCTAssertEqual(app.pendingWindow, .init(link: Self.notepad(at: Self.new), windowID: 7,
                                                windowClass: "Notepad", pid: 70))
        XCTAssertEqual(app.leftOpen,
                       [.init(link: AppLink(host: Self.new, name: "Paint"), windowID: 8,
                              windowClass: "Paint", pid: 80),
                        .init(link: nil, windowID: 9, windowClass: "Dialog", pid: 80)])
        XCTAssertEqual(app.picker?.isOpening, false)
        XCTAssertEqual(shown.map(\.quietly), [false, true], "it took the keyboard")
    }

    /// In use, it goes on being the window in use.
    func testAListInUseKeepsTheKeyboard() throws {
        try moveWhileProving(during: { [app] in
            let list = app?.picker
            app?.isInUse = { $0 === list?.window }
        })
        XCTAssertEqual(shown.map(\.quietly), [false, false])
    }

    /// An app clicked just before the list moved goes on opening: the new list
    /// says so, and takes no second one meanwhile. And it is streamed from
    /// where the PC is, or the next loss would look for it where it was.
    func testAnOpenUnderWayGoesOnFromTheNewAddress() throws {
        try moveWhileProving(during: { [app] in
            let list = try XCTUnwrap(app?.picker)
            list.present(windows: [Self.window], apps: [])
            try self.pressReturn(in: list)
            // The windows Try Again brings back beside it, and a drop said over
            // what the list was saying of the open.
            app?.comingBack = [.init(link: AppLink(host: Self.old, name: "Paint"), windowID: 8,
                                     windowClass: "Paint", pid: 80)]
            list.showFailure("The connection dropped.", isConnection: true)
        })
        let list = try XCTUnwrap(app.picker)
        XCTAssertTrue(list.isOpening, "a second one could be opened beside it")
        XCTAssertEqual(list.statusText, "Opening Notepad on TEST-PC…")

        // The PC agreed to stream it, asked with the address it was clicked at.
        XCTAssertEqual(app.leaveListForStream(from: Self.old), Self.new)
        XCTAssertNil(app.picker)
        XCTAssertEqual(app.streamHost, Self.new)
        XCTAssertEqual(app.streamLink, Self.notepad(at: Self.new))
        XCTAssertEqual(app.lastStreamed, Self.notepad(at: Self.new))
        XCTAssertEqual(app.bringingBack.map(\.link), [AppLink(host: Self.new, name: "Paint")])
    }

    /// Paint, picked just before the list moved, is started, not taken to be
    /// the Paint 3D already open: which apps there are is known all along, not
    /// only once the new list has asked.
    func testAnAppPickedAsTheListMovesIsNotTakenForAnother() throws {
        let seen = Observations()
        let paint = RemoteApp(name: "Paint", path: "paint.lnk")
        try moveWhileProving(during: { [app] in
            let list = try XCTUnwrap(app?.picker)
            let apps = [paint, RemoteApp(name: "Paint 3D", path: "paint3d.lnk")]
            app?.pickerApps = apps
            list.present(windows: [], apps: apps)
            list.highlight(.launch(paint))
            try pressReturn(in: list)
        }, after: { connection, channel in
            // The windows there are, and nothing else is answered.
            var isFirst = true
            while let record = connection.readRecord(timeout: 60),
                  let request = try? channel.openAsHost(record),
                  let command = ScriptedHost.json(String(decoding: request, as: UTF8.self))?["cmd"]
                    as? String {
                seen.append("asked", command)
                guard isFirst, command == "windows" else { continue }
                isFirst = false
                connection.sendRecord(#"{"type":"windows","windows":[{"id":5,"pid":6,"#
                    + #""title":"Untitled - Paint 3D","class":"P","x":0,"y":0,"w":10,"h":10}]}"#,
                                      sealedBy: channel)
            }
        })
        func asked() -> [String] { seen.get("asked") as? [String] ?? [] }
        // What the list asks by itself opens nothing.
        let ofTheList = ["windows", "apps", "ping", "icon", "wakeInfo"]
        waitUntil("it is opened") { asked().contains { !ofTheList.contains($0) } }
        XCTAssertTrue(asked().contains("launch"), "\(asked())")
    }

    /// Lost through Tailscale and found at home, the PC is asked for the
    /// picture its new address can carry, by an app picked before the move.
    func testAnOpenAsksForWhatTheNewAddressCanCarry() throws {
        let away = "test-pc.example.ts.net"
        func bitrate(_ host: String) -> Int {
            StreamSettings.shared.apply(to: StreamConfig(), host: host).bitrateKbps * 1000
        }
        XCTAssertNotEqual(bitrate(away), bitrate(Self.new), "nothing here to tell them apart by")
        let seen = Observations()
        pair(at: away)
        try moveWhileProving(from: away, during: { [app] in
            let list = try XCTUnwrap(app?.picker)
            list.present(windows: [Self.window], apps: [])
            try pressReturn(in: list)
        }, after: { connection, channel in
            Self.answerEverything(connection, channel) { request in
                if request["cmd"] as? String == "media" { seen.set("bitrate", request["bitrate"]) }
            }
        })
        waitUntil("the stream is asked for") { seen.get("bitrate") != nil }
        XCTAssertEqual(seen.get("bitrate") as? Int, bitrate(Self.new))
    }

    /// The new list shows what the PC has while the open goes on, and goes on
    /// saying what is being opened.
    func testAListThatTookOverAnOpenIsFilled() throws {
        let list = AppPicker(host: Self.new, onChoose: { _ in }, onCancel: {})
        list.showBusy("Opening Notepad on TEST-PC…")
        list.present(windows: [Self.window], apps: [])
        XCTAssertEqual(table(in: list)?.numberOfRows, 1)
        XCTAssertEqual(list.statusText, "Opening Notepad on TEST-PC…")
        XCTAssertTrue(list.isOpening)
        func views(in view: NSView?) -> [NSView] { (view?.subviews ?? []).flatMap { [$0] + views(in: $0) } }
        let all = views(in: list.window.contentView)
        // The footer's spins, and not the list's own as well.
        XCTAssertEqual(all.compactMap { $0 as? NSProgressIndicator }.filter { !$0.isHidden }.count, 1)
        XCTAssertEqual(all.compactMap { $0 as? NSButton }.filter { $0.title == "Open" }.map(\.isEnabled),
                       [false])
        // From then on it is left alone, as any list with an open under way is.
        list.present(windows: [], apps: [])
        XCTAssertEqual(table(in: list)?.numberOfRows, 1)
    }

    /// An open whose row is not in the list selects none. ↓ then goes to the
    /// first, not past it, and the next refresh leaves it where it went.
    func testArrowingWhileAnOpenHasNoRow() throws {
        let list = AppPicker(host: Self.new, onChoose: { _ in }, onCancel: {})
        list.showBusy("Opening Gone…", key: "Gone/9")
        let windows = (1...3).map { id in
            RemoteWindow(id: UInt64(id), pid: id, title: "\(id)", className: "W", x: 0, y: 0, width: 80,
                         height: 60, isOccluded: false, occludedBy: nil, captionInset: 0)
        }
        list.present(windows: windows, apps: [])
        let table = try XCTUnwrap(self.table(in: list))
        XCTAssertEqual(table.selectedRow, -1)
        func down() {
            _ = list.control(NSControl(), textView: NSTextView(),
                             doCommandBy: #selector(NSResponder.moveDown(_:)))
        }
        down()
        XCTAssertEqual(table.selectedRow, 0)
        down()
        list.present(windows: windows, apps: [])
        XCTAssertEqual(table.selectedRow, 1)
        // Its window closed: nothing stands in for it.
        list.present(windows: [windows[0], windows[2]], apps: [])
        XCTAssertEqual(table.selectedRow, -1)
    }

    /// The row being opened is the one marked on the new list, whichever comes
    /// first there: its window cannot be quit under the open, and Return after
    /// a failure tries it again.
    func testTheRowBeingOpenedIsTheSameOneOnTheNewList() throws {
        let calculator = RemoteWindow(
            id: 3, pid: 30, title: "Calculator", className: "Calculator", x: 0, y: 0, width: 80,
            height: 60, isOccluded: false, occludedBy: nil, captionInset: 0)
        try moveWhileProving(during: { [app] in
            let list = try XCTUnwrap(app?.picker)
            list.present(windows: [Self.window], apps: [])
            try self.pressReturn(in: list)
        })
        let list = try XCTUnwrap(app.picker)
        // An empty answer first does not keep the next from filling it.
        list.present(windows: [], apps: [])
        let table = try XCTUnwrap(table(in: list))
        // Nor one without it, on which no other row stands in for it.
        list.present(windows: [calculator], apps: [])
        XCTAssertEqual(table.selectedRow, -1)
        list.present(windows: [calculator, Self.window], apps: [])
        XCTAssertEqual(table.numberOfRows, 2)
        XCTAssertEqual(table.selectedRow, 1, "Calculator was marked as opening")
        XCTAssertEqual(list.busyKey, AppPicker.key(of: .running(Self.window)))
        list.clearBusy()
        list.present(windows: [calculator, Self.window], apps: [])
        XCTAssertEqual(table.selectedRow, 1, "Return would open Calculator")
        table.deselectAll(nil)
        list.present(windows: [calculator, Self.window], apps: [])
        XCTAssertEqual(table.selectedRow, -1, "a refresh selected Calculator")
    }

    /// An open that failed before the list moved is over on the new one too.
    func testAnOpenThatEndedIsNotTakenAlong() throws {
        try moveWhileProving(during: { [app] in
            let list = try XCTUnwrap(app?.picker)
            list.present(windows: [Self.window], apps: [])
            list.showBusy("Opening Notepad on TEST-PC…")
            list.clearBusy()
        })
        XCTAssertEqual(app.picker?.isOpening, false, "nothing would ever end it")
    }

    // MARK: - A refusal for good

    /// The PC is back where it was, streaming to another Mac: the search for
    /// the app a launcher asked for is over, and the list says why.
    func testARefusalForGoodEndsTheSearch() throws {
        try loseStream()
        app.pendingOpen = Self.notepad(at: Self.old)
        app.showPicker(host: Self.old, reusing: agent)
        XCTAssertTrue(network.isSearched)
        try listenRefusing(on: Self.old)
        agent.retryUnanswered()
        waitUntil("it is said") { app.picker?.statusText == ScriptedHost.anotherMac }
        XCTAssertFalse(network.isSearched)
        XCTAssertFalse(agent.willReconnect)
        XCTAssertEqual(app.pickerHost, Self.old)
    }

    /// Refused for good before the stream was left: nothing is looked for.
    func testAPCThatHasRefusedForGoodIsNotLookedFor() throws {
        try loseStream()
        try listenRefusing(on: Self.old)
        agent.retryUnanswered()
        waitUntil("it is refused") { !agent.willReconnect }
        app.showPicker(host: Self.old, reusing: agent)
        XCTAssertEqual(app.picker?.statusText, ScriptedHost.anotherMac)
        XCTAssertEqual(network.searches, 0)
    }

    // MARK: - Icons

    /// An icon asked for as the connection dropped is asked for again the next
    /// time its row is drawn; one the PC has not got is not.
    func testAnIconLostWithTheConnectionIsAskedForAgain() throws {
        let back = Held()
        let seen = Observations()
        let host = ScriptedHost { index, connection in
            if index > 0 { back.wait() }
            connection.greetWithoutAuth()
            while let request = ScriptedHost.json(connection.readLine(timeout: 30)) {
                let command = request["cmd"] as? String ?? ""
                seen.append("asked\(min(index, 1))", command)
                if index == 0 { return connection.close() }
                connection.send(command == "windows" ? ScriptedHost.windows
                                : #"{"type":"\#(command)","ok":false}"#)
            }
        }
        let port = try host.start()
        hosts.append(host)
        agent = AgentConnection(host: Self.old, port: port)
        agent.connect()
        waitUntil("connected") { agent.isSessionUp }
        let list = AppPicker(host: Self.old, onChoose: { _ in }, onCancel: {})
        list.agent = agent
        list.present(windows: [Self.window], apps: [])
        let table = try XCTUnwrap(table(in: list))
        func draw() { _ = list.tableView(table, viewFor: nil, row: 0) }
        func asked(_ connection: Int) -> [String] { seen.get("asked\(connection)") as? [String] ?? [] }

        draw()
        waitUntil("it is lost") { asked(0) == ["icon"] && !agent.isSessionUp }
        waitUntil("the PC is knocked for again") { back.isReached }
        spin(0.2)
        back.release()
        waitUntil("connected again") { agent.isSessionUp }
        waitUntil("it is asked for again") {
            draw()
            return asked(1).contains("icon")
        }
        // Answered in order: with this one answered, the icon's was too.
        var answered = false
        agent.windows { _ in DispatchQueue.main.async { answered = true } }
        waitUntil("answered") { answered }
        draw()
        answered = false
        agent.windows { _ in DispatchQueue.main.async { answered = true } }
        waitUntil("answered") { answered }
        XCTAssertEqual(asked(1).filter { $0 == "icon" }.count, 1, "no icon is an answer")
    }

    // MARK: - Helpers

    private static func notepad(at host: String) -> AppLink { AppLink(host: host, name: "Notepad") }

    private static let window = RemoteWindow(
        id: 7, pid: 70, title: "Notepad", className: "Notepad", x: 0, y: 0, width: 800, height: 600,
        isOccluded: false, occludedBy: nil, captionInset: 0)

    /// One the PC may stream without a question about its real monitor.
    private static let virtualDisplay = ScriptedHost.displays
        .replacingOccurrences(of: #""adapter":"x""#, with: #""adapter":"Virtual Display Driver""#)

    /// Connect to the PC at the old address, and lose it there.
    private func loseStream() throws {
        let lose = DispatchSemaphore(value: 0)
        let host = ScriptedHost { _, connection in
            _ = connection.greetAndAuthenticate(token: Self.token, displays: Self.virtualDisplay)
            _ = lose.wait(timeout: .now() + 30)
            connection.close()
        }
        port = try host.start()
        TokenStore.set(Self.token, for: Self.old)
        agent = AgentConnection(host: Self.old, port: port, token: Self.token)
        let states = StateRecord(agent)
        agent.connect()
        waitUntil("connected") { agent.isSessionUp }
        XCTAssertEqual(TokenStore.name(for: Self.old), "TEST-PC")
        host.stop()
        lose.signal()
        waitUntil("nothing answers") { states.failures.contains { !$0.contains("dropped") } }
        XCTAssertTrue(agent.isReconnecting)
    }

    /// The list moves to the new address, with `during` run on the old list
    /// while the PC there has yet to prove itself.
    /// - Parameter after: what that PC does then; asked for its lists, it
    ///   says nothing unless this does, and what waits for them waits.
    /// - Parameter list: where the list has the PC.
    private func moveWhileProving(from list: String = old, during: () throws -> Void,
                                  after: ((ScriptedConnection, ChannelCrypto) -> Void)? = nil) throws {
        let proof = Held()
        try loseStream()
        try listen(on: Self.new) { _, connection in
            let session = connection.greetAndAuthenticate(
                token: Self.token, displays: Self.virtualDisplay, beforeAnswer: proof.wait)
            if let session { after?(connection, session.channel) }
        }
        network.there = [.init(name: "TEST-PC", address: Self.new)]
        app.showPicker(host: list, reusing: agent)
        waitUntil("the PC is asked to prove itself") { proof.isReached }
        try during()
        proof.release()
        waitUntil("the list has moved") { app.pickerHost == Self.new }
    }

    @discardableResult
    private func listen(on address: String,
                        _ script: @escaping (Int, ScriptedConnection) -> Void) throws -> ScriptedHost {
        let host = ScriptedHost(script: script)
        _ = try host.start(on: NWEndpoint.Host(address), port: port)
        hosts.append(host)
        return host
    }

    @discardableResult
    private func listenForThePC(on address: String) throws -> ScriptedHost {
        try listen(on: address) { _, connection in
            _ = connection.greetAndAuthenticate(token: Self.token)
        }
    }

    /// The PC, in use by another Mac.
    private func listenRefusing(on address: String) throws {
        try listen(on: address) { _, connection in
            connection.send(ScriptedHost.busy(holder: "other"))
            _ = connection.readLine(timeout: 5)
        }
    }

    private func pair(at address: String) {
        TokenStore.set(Self.token, for: address)
        TokenStore.setName("TEST-PC", for: address)
    }

    /// Its displays and windows when asked, and no to everything else.
    private static func answerEverything(_ connection: ScriptedConnection, _ channel: ChannelCrypto,
                                         heard: ([String: Any]) -> Void) {
        while let record = connection.readRecord(timeout: 60),
              let plain = try? channel.openAsHost(record),
              let request = ScriptedHost.json(String(decoding: plain, as: UTF8.self)),
              let command = request["cmd"] as? String {
            heard(request)
            let answer = switch command {
            case "displays": virtualDisplay
            case "windows": ScriptedHost.windows
            case "ping": #"{"type":"pong"}"#
            default: #"{"type":"\#(command)","ok":false}"#
            }
            connection.sendRecord(answer, sealedBy: channel)
        }
    }

    /// Open the selected row.
    private func pressReturn(in list: AppPicker) throws {
        try XCTUnwrap(table(in: list)).keyDown(with: NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: list.window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!)
        XCTAssertTrue(list.isOpening)
    }

    private func table(in list: AppPicker) -> NSTableView? {
        func find(_ view: NSView?) -> NSTableView? {
            (view as? NSTableView) ?? view?.subviews.lazy.compactMap(find).first
        }
        return find(list.window.contentView)
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                           _ holds: () -> Bool) {
        let end = Date().addingTimeInterval(60)
        while !holds(), Date() < end { spin(0.02) }
        XCTAssertTrue(holds(), what, file: file, line: line)
    }
}

/// The network a PC is looked for on: who answers on it by name, and which
/// addresses a knock is answered at.
private final class SearchedNetwork {
    /// Told to the search under way as well as to the next.
    var there: [DiscoveredHost] = [] { didSet { tell?(there) } }
    /// Asked on whichever thread knocks.
    var reachable: (String) -> Bool = { _ in false }
    private(set) var searches = 0
    private var tell: (([DiscoveredHost]) -> Void)?
    private let lock = NSLock()
    private var knocks: [String] = []

    var isSearched: Bool { tell != nil }
    /// Every address knocked at, in order.
    var asked: [String] {
        lock.lock()
        defer { lock.unlock() }
        return knocks
    }

    func discover(_ tell: @escaping ([DiscoveredHost]) -> Void) -> () -> Void {
        searches += 1
        let mine = searches
        self.tell = tell
        tell(there)
        return { [weak self] in if self?.searches == mine { self?.tell = nil } }
    }

    func reach(_ address: String, _ timeoutMs: Int32) -> Bool {
        lock.lock()
        knocks.append(address)
        lock.unlock()
        return reachable(address)
    }
}

/// A point a host's script waits at until the test lets it go on.
private final class Held {
    private let condition = NSCondition()
    private var reached = false
    private var released = false

    var isReached: Bool {
        condition.lock()
        defer { condition.unlock() }
        return reached
    }

    func wait() {
        condition.lock()
        defer { condition.unlock() }
        reached = true
        let end = Date().addingTimeInterval(60)
        while !released, condition.wait(until: end) {}
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}
