import AppKit
import XCTest
@testable import AgentChannel
@testable import MediaSession
@testable import SolStreamClient

/// What the app list makes of the PC's answers, in the app itself over a real
/// connection: a list that is slow to come, one that never does, and one with
/// nothing in it. Only putting the list on screen is stood in for.
final class AppListAnswersTests: XCTestCase {
    private var folder: URL!
    private var app: AppDelegate!
    private var agent: AgentConnection!
    private var host: ScriptedHost!
    private let namesBefore = TokenStore.namesDefaults

    override func setUpWithError() throws {
        _ = NSApplication.shared
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("solstream-answers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        TokenStore.directoryOverride = folder
        TokenStore.namesDefaults = try XCTUnwrap(
            UserDefaults(suiteName: folder.appendingPathComponent("names").path))
        AgentConnection.clientIDDefaultsOverride = try XCTUnwrap(
            UserDefaults(suiteName: folder.appendingPathComponent("defaults").path))
        app = AppDelegate()
        app.showList = { _, _ in }
        app.isInUse = { _ in false }
    }

    override func tearDown() {
        app = nil
        agent?.disconnect()
        agent = nil
        host?.stop()
        AgentConnection.clientIDDefaultsOverride = nil
        TokenStore.directoryOverride = nil
        TokenStore.namesDefaults = namesBefore
        try? FileManager.default.removeItem(at: folder)
    }

    private static let windows = ScriptedHost.windows
    private static let apps = #"{"type":"apps","apps":[{"name":"Paint","path":"C:\\Paint.lnk"}]}"#
    private static let refused = #"{"type":"error","ok":false}"#

    /// The app list of a PC that answers each command as `answer` says.
    private func list(_ answer: @escaping (String) -> String) throws -> AppPicker {
        host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            while let request = ScriptedHost.json(connection.readLine(timeout: 30)),
                  let command = request["cmd"] as? String {
                connection.send(command == "ping" ? #"{"type":"pong"}"# : answer(command))
            }
        }
        agent = AgentConnection(host: "::1", port: try host.start())
        agent.connect()
        waitUntil("connected") { agent.isSessionUp }
        app.showPicker(host: "::1", reusing: agent)
        return try XCTUnwrap(app.picker)
    }

    /// Slow to read its Start Menu, the PC is still being asked.
    func testASlowPCIsNotAnEmptyOne() throws {
        let read = DispatchSemaphore(value: 0)
        defer { read.signal() }
        let lock = NSLock()
        var asked: [String] = []
        let list = try list { command in
            lock.withLock { asked.append(command) }
            if command == "apps" { read.wait(); read.signal(); return Self.apps }
            return command == "windows" ? Self.windows : Self.refused
        }
        waitUntil("asked for its apps") { lock.withLock { asked.contains("apps") } }
        // Windows come and go meanwhile, and the connection's news comes: all
        // that is asked once more, for the windows alone.
        for _ in 0..<5 { agent.onWindowsChanged?() }
        agent.onDisplays?([])
        XCTAssertTrue(words(in: list).contains("Asking the PC what it can run…"))
        XCTAssertEqual(spinners(in: list), 1)
        read.signal()
        waitUntil("both are listed") { self.rows(in: list) == 2 }
        XCTAssertEqual(list.statusText, "1 window open · 1 app")
        XCTAssertEqual(spinners(in: list), 0)
        waitUntil("the windows are asked for again") {
            lock.withLock { asked.filter { $0 == "windows" }.count == 2 }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(lock.withLock { asked }.filter { ["windows", "apps"].contains($0) }, ["windows", "apps", "windows"])
    }

    /// The same over a stream, and what was open last is what is listed.
    func testAddAppAsksASlowPCOnce() throws {
        let read = DispatchSemaphore(value: 0)
        defer { read.signal() }
        let lock = NSLock()
        var asked: [String]?
        _ = try list { command in
            if command == "apps" {
                if lock.withLock({ asked?.append(command) }) != nil { read.wait(); read.signal() }
                return Self.apps
            }
            guard command == "windows" else { return Self.refused }
            let first = lock.withLock { asked?.append(command); return asked?.count == 1 }
            return first ? Self.windows : #"{"type":"windows","windows":[]}"#
        }
        waitUntil("the first list is there") { app.picker.map { rows(in: $0) > 0 } == true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        lock.withLock { asked = [] }
        app.showAddPicker(host: "::1", agent: agent)
        let list = try XCTUnwrap(app.addPicker)
        waitUntil("asked for its apps") { lock.withLock { asked?.contains("apps") } == true }
        for _ in 0..<5 { agent.onWindowsChanged?() }
        app.refillAddPicker?()
        read.signal()
        waitUntil("the app alone is listed") { list.statusText == "1 app" }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(lock.withLock { asked }, ["windows", "apps", "windows"])
        XCTAssertEqual(rows(in: list), 1)
    }

    /// A list another has taken the place of asks for nothing more, whatever
    /// was still to be asked: only the new one does.
    func testAListPutAwayAsksNoMore() throws {
        let read = DispatchSemaphore(value: 0)
        defer { read.signal() }
        let lock = NSLock()
        var asked: [String] = []
        _ = try list { command in
            lock.withLock { asked.append(command) }
            if command == "apps" { read.wait(); read.signal(); return Self.apps }
            return command == "windows" ? Self.windows : Self.refused
        }
        waitUntil("asked for its apps") { lock.withLock { asked.contains("apps") } }
        agent.onWindowsChanged?()
        app.showPicker(host: "::1", reusing: agent)
        let list = try XCTUnwrap(app.picker)
        read.signal()
        waitUntil("both are listed") { self.rows(in: list) == 2 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(lock.withLock { asked }.filter { ["windows", "apps"].contains($0) },
                       ["windows", "apps", "windows", "apps"])
    }

    /// Closed while the PC says which windows are open, a list does not go on
    /// to have it read its Start Menu.
    func testAListClosedMeanwhileDoesNotAskForTheApps() throws {
        for adding in [false, true] {
            let read = DispatchSemaphore(value: 0)
            defer { read.signal() }
            let lock = NSLock()
            var asked: [String] = [], holds = !adding
            _ = try list { command in
                let held = lock.withLock { asked.append(command); return holds }
                if command == "windows", held { read.wait(); read.signal(); return Self.windows }
                return command == "windows" ? Self.windows : command == "apps" ? Self.apps : Self.refused
            }
            if adding {
                waitUntil("the first list is there") { app.picker.map { rows(in: $0) == 2 } == true }
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                lock.withLock { asked = []; holds = true }
                app.showAddPicker(host: "::1", agent: agent)
            }
            waitUntil("asked for its windows") { lock.withLock { asked.contains("windows") } }
            let list = try XCTUnwrap(adding ? app.addPicker : app.picker)
            if adding { list.onCloseButton?() } else { app.forgetPicker() }
            read.signal()
            var answered = false
            agent.windows { _ in DispatchQueue.main.async { answered = true } }
            waitUntil("answered") { answered }
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            XCTAssertFalse(lock.withLock { asked }.contains("apps"), "adding: \(adding)")
            agent.disconnect()
            host.stop()
            app = AppDelegate()
            app.showList = { _, _ in }
            app.isInUse = { _ in false }
        }
    }

    /// Scrolled through, a long list does not have the PC send every icon
    /// before it opens the app then chosen. Those in view come first, and the
    /// rest of them once nothing is being opened.
    func testAnAppDoesNotWaitBehindTheIcons() throws {
        let many = (100..<300).map { #"{"name":"App \#($0)","path":"\#($0).lnk"}"# }.joined(separator: ",")
        let lock = NSLock()
        var asked: [String] = []
        let failing = DispatchSemaphore(value: 0)
        defer { failing.signal() }
        let list = try list { command in
            lock.withLock { asked.append(command) }
            switch command {
            case "icon": Thread.sleep(forTimeInterval: 0.02); return Self.refused
            case "apps": return #"{"type":"apps","apps":[\#(many)]}"#
            case "windows": return #"{"type":"windows","windows":[]}"#
            case "launch": failing.wait(); return Self.refused
            default: return Self.refused
            }
        }
        func icons() -> Int { lock.withLock { asked.filter { $0 == "icon" }.count } }
        waitUntil("listed") { rows(in: list) == 200 }
        let table = try XCTUnwrap(table(in: list))
        list.window.contentView?.layoutSubtreeIfNeeded()
        waitUntil("the first icons are asked for") { icons() > 0 }
        for row in stride(from: 0, to: 200, by: 4) {
            table.scrollRowToVisible(row)
            list.window.contentView?.layoutSubtreeIfNeeded()
            table.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        let before = icons()
        lock.withLock { asked = [] }
        list.onChoose(.launch(RemoteApp(name: "App 299", path: "299.lnk")))
        waitUntil("it is started") { lock.withLock { asked.contains("launch") } }
        XCTAssertGreaterThan(before, 4)
        XCTAssertLessThanOrEqual(icons(), 4)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let meanwhile = icons()
        failing.signal()
        waitUntil("it has failed") { !list.isOpening }
        waitUntil("the icons go on") { icons() > meanwhile }
    }

    /// The connection goes while icons are being asked for, and the PC that is
    /// back does not send its lists: the rows still there ask for theirs again,
    /// with nobody scrolling. One it says it has none for is not asked for
    /// twice over the same connection.
    func testIconsAreAskedForAgainOnceThePCIsBack() throws {
        let lock = NSLock()
        var asked: [Int: [String]] = [:]
        host = ScriptedHost { number, connection in
            connection.greetWithoutAuth()
            while let request = ScriptedHost.json(connection.readLine(timeout: 30)),
                  let command = request["cmd"] as? String {
                let id = request["path"] as? String ?? (request["id"] as? NSNumber)?.stringValue ?? "?"
                let again = lock.withLock { () -> Bool in
                    if command == "icon" { asked[number, default: []].append(id) }
                    return asked.keys.contains { $0 != number }
                }
                switch command {
                case "ping": connection.send(#"{"type":"pong"}"#)
                case "windows" where !again: connection.send(Self.windows)
                case "apps" where !again: connection.send(Self.apps)
                case "icon" where !again: return connection.close()
                default: connection.send(Self.refused)
                }
            }
        }
        agent = AgentConnection(host: "::1", port: try host.start())
        agent.connect()
        waitUntil("connected") { agent.isSessionUp }
        app.showPicker(host: "::1", reusing: agent)
        let list = try XCTUnwrap(app.picker)
        waitUntil("listed") { rows(in: list) == 2 }
        list.window.contentView?.layoutSubtreeIfNeeded()
        waitUntil("asked for, and the connection gone") { lock.withLock { asked.count == 1 } }
        let every = { lock.withLock { asked.filter { $0.value.count >= 2 }.map(\.value) } }
        waitUntil("asked for again") { every().contains { Set($0).count == 2 } }
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertEqual(rows(in: list), 2)
        let last = try XCTUnwrap(lock.withLock { asked.max { $0.key < $1.key }?.value })
        XCTAssertEqual(last.count, Set(last).count, "asked for twice: \(last)")
    }

    /// Nothing open and no apps given, with the PC being asked again already:
    /// the list says it is asking, not nothing at all.
    func testAskedAgainAtOnceIsStillAsking() throws {
        let lock = NSLock()
        let first = DispatchSemaphore(value: 0), second = DispatchSemaphore(value: 0)
        defer { for _ in 0..<2 { first.signal(); second.signal() } }
        var asked = [String: Int]()
        let main = try list { command in
            let count = lock.withLock { asked[command, default: 0] += 1; return asked[command]! }
            if command == "apps" {
                if count % 2 == 1 { first.wait(); return Self.refused }
                return Self.apps
            }
            guard command == "windows" else { return Self.refused }
            if count % 2 == 0 { second.wait() }
            return #"{"type":"windows","windows":[]}"#
        }
        for adding in [false, true] {
            if adding { app.showAddPicker(host: "::1", agent: agent) }
            let list = adding ? try XCTUnwrap(app.addPicker) : main
            let before = adding ? 2 : 0
            waitUntil("asked for its apps") { lock.withLock { asked["apps"] == before + 1 } }
            agent.onWindowsChanged?()
            first.signal()
            waitUntil("asked again") { lock.withLock { asked["windows"] == before + 2 } }
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            XCTAssertTrue(words(in: list).contains("Asking the PC what it can run…"), "a blank card")
            XCTAssertNil(list.failureShown)
            second.signal()
            waitUntil("the app is listed") { list.statusText == "1 app" }
        }
    }

    /// What is open is listed without the apps, and said to be without them;
    /// and the failure goes once the PC does send them.
    func testNoAppsIsSaidUntilTheyCome() throws {
        for adding in [false, true] {
            let lock = NSLock()
            var sends = false
            var list = try self.list { command in
                if command == "apps" { return lock.withLock { sends } ? Self.apps : Self.refused }
                return command == "windows" ? Self.windows : Self.refused
            }
            if adding {
                app.showAddPicker(host: "::1", agent: agent)
                list = try XCTUnwrap(app.addPicker)
            }
            waitUntil("it is said") { list.failureShown != nil }
            XCTAssertTrue(list.statusText.contains("didn't send its list of apps"), list.statusText)
            XCTAssertEqual(rows(in: list), 1)
            // A refresh of the windows alone does not take it back.
            if adding {
                agent.onWindowsChanged?()
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
                XCTAssertNotNil(list.failureShown)
            }
            lock.withLock { sends = true }
            if adding { app.refillAddPicker?() } else { agent.onDisplays?([]) }
            waitUntil("the apps are listed") { self.rows(in: list) == 2 }
            XCTAssertNil(list.failureShown)
            XCTAssertEqual(list.statusText, "1 window open · 1 app")
            agent.disconnect()
            host.stop()
            app = AppDelegate()
            app.showList = { _, _ in }
            app.isInUse = { _ in false }
        }
    }

    /// Add App's list, of a PC that gives none.
    func testAddAppSaysWhenNoListCame() throws {
        _ = try list { _ in Self.refused }
        app.showAddPicker(host: "::1", agent: agent)
        let list = try XCTUnwrap(app.addPicker)
        waitUntil("it is said") { list.failureShown != nil }
        XCTAssertTrue(list.statusText.contains("Choose Cancel, then Add App again."), list.statusText)
        XCTAssertFalse(words(in: list).contains { $0.contains("no open windows") })
    }

    /// A PC that gives no list is not one with nothing on it.
    func testNoAnswerIsNotAnEmptyPC() throws {
        let list = try list { _ in Self.refused }
        waitUntil("it is said") { list.failureShown != nil }
        XCTAssertTrue(list.statusText.contains("didn't send its list"), list.statusText)
        XCTAssertFalse(words(in: list).contains { $0.contains("no open windows") })
        XCTAssertEqual(spinners(in: list), 0)
    }

    /// Said where the list would be, with a way to ask again that does not go
    /// by the connect window; and the answer takes its place.
    func testTryAgainAsksForTheListAgain() throws {
        let gives = NSLock()
        var answers = false
        let list = try list { command in
            gives.lock(); defer { gives.unlock() }
            guard answers else { return Self.refused }
            return command == "windows" ? Self.windows : command == "apps" ? Self.apps : Self.refused
        }
        waitUntil("it is said") { list.failureShown == .list }
        XCTAssertTrue(words(in: list).contains("::1 didn't send its list of windows and apps."),
                      "\(words(in: list))")
        let again = try XCTUnwrap(button("Try Again", in: list))

        again.performClick(nil)
        XCTAssertNil(list.failureShown)
        XCTAssertNil(button("Try Again", in: list), "asked already")
        XCTAssertTrue(words(in: list).contains("Asking the PC what it can run…"))
        waitUntil("no list again") { list.failureShown == .list }

        gives.lock(); answers = true; gives.unlock()
        try XCTUnwrap(button("Try Again", in: list)).performClick(nil)
        waitUntil("both are listed") { self.rows(in: list) == 2 }
        XCTAssertNil(list.failureShown)
        XCTAssertNil(button("Try Again", in: list))
        XCTAssertEqual(list.statusText, "1 window open · 1 app")
    }

    /// The button of that title on show, if there is one.
    private func button(_ title: String, in list: AppPicker) -> NSButton? {
        func find(_ view: NSView) -> NSButton? {
            guard !view.isHidden else { return nil }
            if let button = view as? NSButton, button.title == title { return button }
            return view.subviews.lazy.compactMap(find).first
        }
        return list.window.contentView.flatMap(find)
    }

    /// The only window open is the one being streamed, or there is none, and
    /// the apps are refused: said, and the card does not call the PC empty.
    func testNoAppsAndNoWindowsIsNotAnEmptyPC() throws {
        let none = #"{"type":"windows","windows":[]}"#
        let main = try list { $0 == "windows" ? none : Self.refused }
        app.showAddPicker(host: "::1", agent: agent)
        for list in [main, try XCTUnwrap(app.addPicker)] {
            waitUntil("it is said") { list.failureShown == .list }
            XCTAssertTrue(list.statusText.contains("didn't send its list of apps"), list.statusText)
            XCTAssertFalse(words(in: list).contains { $0.contains("no open windows") })
        }
    }

    /// The last window open closes: its row goes, apps or no apps.
    func testAClosedWindowLeavesAListWithoutApps() throws {
        let lock = NSLock()
        var open = true
        let list = try list {
            guard $0 == "windows" else { return Self.refused }
            return lock.withLock { open } ? Self.windows : #"{"type":"windows","windows":[]}"#
        }
        waitUntil("listed") { self.rows(in: list) == 1 }
        lock.withLock { open = false }
        agent.onWindowsChanged?()
        waitUntil("the row is gone") { self.rows(in: list) == 0 }
    }

    /// A window opening before the first answer sends a second request for the
    /// windows ahead of the one for the apps.
    func testAddAppSaysNoAppsCameWhenARefreshWentAhead() throws {
        _ = try list { $0 == "windows" ? Self.windows : Self.refused }
        app.showAddPicker(host: "::1", agent: agent)
        agent.onWindowsChanged?()
        let list = try XCTUnwrap(app.addPicker)
        waitUntil("it is said") { list.failureShown == .list }
        XCTAssertEqual(rows(in: list), 1)
    }

    /// An app waiting to open does not wait on for a list that did not come.
    func testAWaitingLauncherIsToldNoListCame() throws {
        let lock = NSLock()
        var answers = true
        let list = try list { command in
            guard lock.withLock({ answers }) else { return Self.refused }
            return command == "windows" ? Self.windows : command == "apps" ? Self.apps : Self.refused
        }
        waitUntil("listed") { self.rows(in: list) == 2 }
        lock.withLock { answers = false }
        // The greeting asks for the lists too, and may have been answered
        // just before that, its windows and then its apps: shown before the
        // launcher is clicked, or it opens the app from them.
        for _ in 0..<2 {
            var passed = false
            agent.windows { _ in DispatchQueue.main.async { passed = true } }
            waitUntil("what was answered is shown") { passed }
        }
        // Over an older failure too: the launcher is the newer.
        list.showFailure("Couldn't open Notepad.")
        app.pendingOpen = AppLink(host: "::1", name: "Paint", path: #"C:\Paint.lnk"#)
        agent.onDisplays?([])
        waitUntil("it is said") { list.failureShown == .list }
        XCTAssertEqual(spinners(in: list), 0)
        // Told so, it is not opened by surprise at the next window.
        XCTAssertNil(app.pendingOpen)
    }

    /// Another Mac took the PC from the stream and is gone again: a launcher
    /// for another app opens it at the first click, over a new connection.
    func testALauncherAfterThePCWentToAnotherMacConnectsAgain() throws {
        let token = "00112233445566778899aabbccddeeff"
        let lose = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var launched: [String] = []
        host = ScriptedHost { index, connection in
            if index == 1 {
                connection.send(ScriptedHost.busy(offering: ScriptedHost.randomHex(32)))
                _ = connection.readLine(timeout: 5)
                connection.send(ScriptedHost.busy(holder: "other"))
                Thread.sleep(forTimeInterval: 0.2)
                return connection.close()
            }
            guard let channel = connection.greetAndAuthenticate(token: token)?.channel else { return }
            if index == 0 {
                _ = lose.wait(timeout: .now() + 20)
                return connection.close()
            }
            while let record = connection.readRecord(timeout: 30),
                  let plain = try? channel.openAsHost(record),
                  let request = ScriptedHost.json(String(decoding: plain, as: UTF8.self)),
                  let command = request["cmd"] as? String {
                if command == "launch" {
                    lock.withLock { launched.append(request["path"] as? String ?? "") }
                }
                connection.sendRecord(command == "ping" ? #"{"type":"pong"}"#
                    : command == "windows" ? Self.windows
                    : command == "apps" ? Self.apps
                    : command == "displays" ? ScriptedHost.displays : Self.refused,
                                      sealedBy: channel)
            }
        }
        let port = try host.start()
        TokenStore.set(token, for: "::1")
        app.showsWindows = false
        app.didFinishLaunching = true
        app.newConnection = { AgentConnection(host: $0, port: port, token: token) }
        agent = app.newConnection("::1")
        agent.connect()
        waitUntil("connected") { agent.isSessionUp }
        app.agent = agent
        app.streamHost = "::1"
        app.session = AppWindow.unshownSession()
        app.streamDisplay = RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 0, y: 0,
                                          width: 3600, height: 2338, isPrimary: true,
                                          isCaptured: true)
        let window = RemoteWindow(id: 1, pid: 1, title: "Notepad", className: "Notepad", x: 0, y: 0,
                                  width: 800, height: 600, isOccluded: false, occludedBy: nil,
                                  captionInset: 0)
        XCTAssertNotNil(app.addAppWindow(
            target: window, tile: CGRect(x: 0, y: 0, width: 800, height: 600),
            link: AppLink(host: "::1", name: "Notepad", path: #"C:\Notepad.lnk"#)))
        lose.signal()
        waitUntil("the PC is another Mac's") { !agent.willReconnect }

        let launcher = folder.appendingPathComponent("Paint." + AppLink.fileExtension)
        try AppLink(host: "::1", name: "Paint", path: #"C:\Paint.lnk"#).encoded().write(to: launcher)
        app.application(NSApplication.shared, open: [launcher])
        waitUntil("the app is opened") { lock.withLock { !launched.isEmpty } }
        XCTAssertEqual(lock.withLock { launched.first }, #"C:\Paint.lnk"#)
        XCTAssertTrue(app.appWindows.isEmpty)
        XCTAssertEqual(host.connections, 3)
        app.agent?.disconnect()
    }

    /// A stream on screen from a PC that, once the Mac is said to have woken,
    /// answers or does not.
    /// - Parameter check: given what was streaming, how long after the wake
    ///   the PC was first asked for a stream, if it has been, and a way to have it fall silent.
    private func afterAWake(answering: Bool,
                            check: (StreamSession, @escaping () -> TimeInterval?, () -> Void) throws -> Void)
        throws {
        let token = "00112233445566778899aabbccddeeff"
        let lock = NSLock()
        var asleep = false
        var asked: Date?
        var pongs = 0
        host = ScriptedHost { _, connection in
            guard let channel = connection.greetAndAuthenticate(token: token)?.channel else { return }
            while let record = connection.readRecord(timeout: 30),
                  let plain = try? channel.openAsHost(record),
                  let request = ScriptedHost.json(String(decoding: plain, as: UTF8.self)),
                  let command = request["cmd"] as? String {
                if command == "media", request["op"] as? String == "open" {
                    lock.withLock { asked = asked ?? Date() }
                }
                if lock.withLock({ asleep }) { continue }
                if command == "ping" { lock.withLock { pongs += 1 } }
                connection.sendRecord(command == "ping" ? #"{"type":"pong"}"#
                    : command == "displays" ? ScriptedHost.displays : Self.refused,
                                      sealedBy: channel)
            }
        }
        agent = AgentConnection(host: "::1", port: try host.start(), token: token)
        agent.connect()
        waitUntil("connected") { agent.isSessionUp && !agent.displays.isEmpty }
        app.showsWindows = false
        app.agent = agent
        app.streamHost = "::1"
        app.session = AppWindow.unshownSession()
        app.streamDisplay = try XCTUnwrap(agent.displays.first)
        app.mediaRequest = AgentConnection.MediaRequest()
        app.streamConfig = StreamConfig(audio: false)
        let window = RemoteWindow(id: 1, pid: 1, title: "Notepad", className: "Notepad", x: 0, y: 0,
                                  width: 800, height: 600, isOccluded: false, occludedBy: nil,
                                  captionInset: 0)
        XCTAssertNotNil(app.addAppWindow(
            target: window, tile: CGRect(x: 0, y: 0, width: 800, height: 600), link: nil))
        if !answering { lock.withLock { asleep = true } }
        let woken = try XCTUnwrap(app.session)
        let before = lock.withLock { pongs }
        let woke = Date()
        app.restartStreamAfterWake()
        try check(woken, { lock.withLock { asked }?.timeIntervalSince(woke) }, {
            waitUntil("the first wake is answered") { lock.withLock { pongs > before } }
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            lock.withLock { asleep = true }
        })
    }

    /// Two seconds on, for the network to be back.
    func testAWakeRestartsTheStreamOfAPCThatAnswers() throws {
        try afterAWake(answering: true) { woken, asked, _ in
            waitUntil("a stream is asked for") { asked() != nil }
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(asked()), 1.9)
            XCTAssertFalse(app.session === woken)
        }
    }

    /// The silent session is left to end by itself, which is what connects
    /// again; stopped, nothing did until the request had timed out.
    func testAWakeLeavesAStreamOnADeadConnectionAlone() throws {
        try afterAWake(answering: false) { woken, asked, _ in
            RunLoop.main.run(until: Date().addingTimeInterval(3))
            XCTAssertNil(asked())
            XCTAssertTrue(app.session === woken)
        }
    }

    /// The Mac sleeps again at once, and wakes with the connection dead: the
    /// answer from before says nothing of it.
    func testAnAnswerFromBeforeASecondSleepRestartsNothing() throws {
        try afterAWake(answering: true) { woken, asked, fallSilent in
            fallSilent()
            app.restartStreamAfterWake()
            RunLoop.main.run(until: Date().addingTimeInterval(3))
            XCTAssertNil(asked())
            XCTAssertTrue(app.session === woken)
        }
    }

    /// Clicked while another app opens, a launcher whose list did not come is
    /// let go as it is when the list does: not opened after that one fails.
    func testALauncherDuringAnOpenIsNotKept() {
        let list = AppPicker(host: "::1", onChoose: { _ in }, onCancel: {})
        list.showBusy("Opening Notepad…")
        app.pendingOpen = AppLink(host: "::1", name: "Paint", path: #"C:\Paint.lnk"#)
        app.listFailed("No list.", on: list)
        XCTAssertNil(app.pendingOpen)
        XCTAssertEqual(list.statusText, "Opening Notepad…")
    }

    /// The connection drops and comes back with the list still not all there:
    /// neither its news nor a further refusal leaves the PC called empty.
    func testAnIncompleteListStaysSoAcrossAReconnect() throws {
        let lock = NSLock()
        var refusesWindows = false
        let main = try list {
            $0 == "windows" && !lock.withLock { refusesWindows }
                ? #"{"type":"windows","windows":[]}"# : Self.refused
        }
        app.showAddPicker(host: "::1", agent: agent)
        let adding = try XCTUnwrap(app.addPicker)
        for list in [main, adding] { waitUntil("it is said") { list.failureShown == .list } }
        lock.withLock { refusesWindows = true }
        for list in [main, adding] {
            list.showWaiting("Reconnecting…")
            XCTAssertFalse(words(in: list).contains { $0.contains("no open windows") })
            list.connectionIsBack()
            XCTAssertNil(list.failureShown)
            XCTAssertFalse(words(in: list).contains { $0.contains("no open windows") })
            XCTAssertTrue(words(in: list).contains("Asking the PC what it can run…"), "a blank card")
        }
        agent.onDisplays?([])
        app.refillAddPicker?()
        for list in [main, adding] { waitUntil("it is said again") { list.failureShown == .list } }
    }

    /// And one with nothing on it still says so.
    func testAnEmptyPCSaysSo() throws {
        let list = try list {
            $0 == "apps" ? #"{"type":"apps","apps":[]}"#
                : $0 == "windows" ? #"{"type":"windows","windows":[]}"# : Self.refused
        }
        waitUntil("it is said") { self.words(in: list).contains { $0.contains("no open windows") } }
        XCTAssertNil(list.failureShown)
    }

    /// Asked which windows are open and not told, the app is not started: it
    /// may be open already, and this would be a second copy.
    func testAnAppIsNotStartedBlind() throws {
        let lock = NSLock()
        var asked: [String] = []
        let list = try list { command in
            let before = lock.withLock { asked.append(command); return asked.filter { $0 == "windows" }.count }
            if command == "apps" { return Self.apps }
            return command == "windows" && before == 1 ? #"{"type":"windows","windows":[]}"# : Self.refused
        }
        waitUntil("listed") { self.rows(in: list) == 1 }
        try XCTUnwrap(table(in: list)).keyDown(with: NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: list.window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!)
        waitUntil("it is said") { list.failureShown != nil }
        XCTAssertTrue(list.statusText.contains("didn't say which windows are open"), list.statusText)
        XCTAssertFalse(list.isOpening)
        XCTAssertFalse(lock.withLock { asked }.contains("launch"))
    }

    // MARK: - Helpers

    private func views(in view: NSView?) -> [NSView] {
        (view?.subviews ?? []).flatMap { [$0] + views(in: $0) }
    }
    private func table(in list: AppPicker) -> NSTableView? {
        views(in: list.window.contentView).lazy.compactMap { $0 as? NSTableView }.first
    }
    private func rows(in list: AppPicker) -> Int { table(in: list)?.numberOfRows ?? 0 }
    private func words(in list: AppPicker) -> [String] {
        views(in: list.window.contentView).compactMap { $0 as? NSTextField }
            .filter { !$0.isHidden }.map(\.stringValue)
    }
    private func spinners(in list: AppPicker) -> Int {
        views(in: list.window.contentView).filter { $0 is NSProgressIndicator && !$0.isHidden }.count
    }
    private func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                           _ holds: () -> Bool) {
        let end = Date().addingTimeInterval(20)
        while !holds(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(holds(), what, file: file, line: line)
    }
}
