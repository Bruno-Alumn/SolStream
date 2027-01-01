import XCTest
@testable import SolStreamClient
@testable import AgentChannel

/// What the Mac keeps of its pairings when a PC or the person changes one: a
/// token forgotten while connected, a PC paired again, renamed, or answering at
/// another's address, and a token file that cannot be read.
final class PairingChangesTests: XCTestCase {
    private var folder: URL!
    private let namesBefore = TokenStore.namesDefaults
    private let old = "00112233445566778899aabbccddeeff"
    private let new = "ffeeddccbbaa99887766554433221100"

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("solstream-pairing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        TokenStore.directoryOverride = folder
        TokenStore.namesDefaults = try XCTUnwrap(
            UserDefaults(suiteName: folder.appendingPathComponent("names").path))
        AgentConnection.clientIDDefaultsOverride = try XCTUnwrap(
            UserDefaults(suiteName: folder.appendingPathComponent("defaults").path))
    }
    override func tearDown() {
        AgentConnection.clientIDDefaultsOverride = nil
        TokenStore.directoryOverride = nil
        TokenStore.namesDefaults = namesBefore
        try? FileManager.default.removeItem(at: folder)
    }

    private func pair(_ host: String, _ name: String?, _ token: String) {
        TokenStore.set(token, for: host)
        if let name { TokenStore.setName(name, for: host) }
    }
    private func forget(_ address: String, _ name: String) {
        PairingForget.forget(hosts: PairingForget.hosts(address: address, name: name), removingLaunchers: false,
                             defaults: UserDefaults(suiteName: folder.appendingPathComponent("p").path)!)
    }
    /// What the next launch of the app would read.
    private func relaunch() { let d = TokenStore.directoryOverride; TokenStore.directoryOverride = d }

    /// "Forget Paired PCs" was undone by the next Wi-Fi blip.
    func testAPairingForgottenWhileConnectedStaysForgotten() throws {
        pair("::1", "TEST-PC", old)
        let lose = DispatchSemaphore(value: 0)
        let host = ScriptedHost { [old] index, c in
            _ = c.greetAndAuthenticate(token: old)
            if index == 0 { _ = lose.wait(timeout: .now() + 10); c.close() }
            else { Thread.sleep(forTimeInterval: 3) }
        }
        let port = try host.start(); defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port); defer { agent.disconnect() }
        let first = expectation(description: "first"), second = expectation(description: "second")
        var n = 0
        agent.onDisplays = { _ in n += 1; if n == 1 { first.fulfill() } else if n == 2 { second.fulfill() } }
        agent.connect()
        wait(for: [first], timeout: 8)
        TokenStore.removeAll()
        relaunch()
        XCTAssertNil(TokenStore.token(for: "::1"))
        lose.signal()
        wait(for: [second], timeout: 12)
        relaunch()
        XCTAssertNil(TokenStore.token(for: "::1"), "forgotten pairing is back on disk")
    }

    /// Add to Dock over Tailscale, for an app added at home: the same
    /// launcher, not a second one, and still the app Launch Services knows.
    func testALauncherIsTheSameAtThePCsOtherAddress() throws {
        pair("192.168.1.20", "TEST-PC", old)
        pair("100.101.102.103", "TEST-PC", old)
        pair("192.168.1.77", "OTHER-PC", new)
        let home = AppLink(host: "192.168.1.20", name: "Paint", path: #"C:\Paint.lnk"#)
        var away = home, other = home
        away.host = "100.101.102.103"
        other.host = "192.168.1.77"
        func identifier(_ launcher: URL) throws -> String? {
            let data = try Data(contentsOf: launcher.appendingPathComponent("Contents/Info.plist"))
            return (try PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any])?["CFBundleIdentifier"] as? String
        }
        let apps = folder.appendingPathComponent("apps", isDirectory: true)
        let first = try AppLauncher.make(home, icon: nil, opener: "x", in: apps)
        let known = try identifier(first)
        let again = try AppLauncher.make(away, icon: nil, opener: "x", in: apps)
        XCTAssertEqual(again.lastPathComponent, first.lastPathComponent)
        XCTAssertEqual(try identifier(again), known)
        XCTAssertEqual(AppLauncher.all(in: apps), [away])

        // Another PC's is another launcher, and the menu names both. By an
        // identifier of its own, with the first PC's old address its now.
        TokenStore.set(new, for: "192.168.1.20")
        TokenStore.setName("OTHER-PC", for: "192.168.1.20")
        let moved = try AppLauncher.make(home, icon: nil, opener: "x", in: apps)
        XCTAssertNotEqual(moved.lastPathComponent, first.lastPathComponent)
        let movedIdentifier = try identifier(moved)
        XCTAssertNotEqual(movedIdentifier, known)
        _ = try AppLauncher.make(home, icon: nil, opener: "x", in: apps)
        XCTAssertEqual(try identifier(moved), movedIdentifier, "kept when it is made again")
        try FileManager.default.removeItem(at: moved)
        pair("192.168.1.20", "TEST-PC", old)
        _ = try AppLauncher.make(other, icon: nil, opener: "x", in: apps)
        XCTAssertEqual(AppLauncher.all(in: apps).count, 2)
        XCTAssertEqual(AppDelegate.dockOpenEntries(launchers: [home, away], last: away,
                                                   streaming: []).map(\.title), ["Open Paint"])
        XCTAssertTrue(AppDelegate.dockOpenEntries(launchers: [home], last: nil,
                                                  streaming: [away]).isEmpty)
        XCTAssertEqual(AppDelegate.dockOpenEntries(launchers: [home, other], last: nil,
                                                   streaming: []).count, 2)
    }

    /// A window put somewhere at home opens there over Tailscale too, until it
    /// is put somewhere else at that address. Not another PC's of the name.
    @MainActor
    func testAWindowsPlaceIsFoundAtThePCsOtherAddress() throws {
        _ = NSApplication.shared
        pair("192.168.1.20", "TEST-PC", old)
        pair("192.168.1.21", "TEST-PC", old)
        pair("100.101.102.103", "TEST-PC", old)
        pair("192.168.1.77", "TEST-PC", new)
        let places = try XCTUnwrap(UserDefaults(suiteName: folder.appendingPathComponent("places").path))
        let screen = try XCTUnwrap(NSScreen.screens.first).visibleFrame
        func link(_ host: String) -> AppLink { AppLink(host: host, name: "Paint", path: #"C:\Paint.lnk"#) }
        func place(_ x: CGFloat) -> StreamPlaces.Place {
            .init(corner: CGPoint(x: screen.minX + x, y: screen.maxY - 30), size: CGSize(width: 500, height: 400))
        }
        func keep(_ x: CGFloat, at host: String) {
            StreamPlaces.keep(place(x), for: StreamPlaces.key(for: link(host)), in: places)
        }
        /// Where the app's window opens at `host`, as the app opens it; nil
        /// for nowhere it was put.
        func opens(at host: String) throws -> CGFloat? {
            let app = AppDelegate()
            app.showsWindows = false
            app.showList = { _, _ in }
            app.agent = AgentConnection(host: host)
            app.streamHost = host
            app.session = AppWindow.unshownSession()
            app.streamDisplay = RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 0, y: 0,
                                              width: 3600, height: 2338, isPrimary: true, isCaptured: true)
            defer { app.leaveHost() }
            let window = try XCTUnwrap(app.addAppWindow(
                target: RemoteWindow(id: 1, pid: 1, title: "Paint", className: "A", x: 0, y: 0, width: 800,
                                     height: 600, isOccluded: false, occludedBy: nil, captionInset: 0),
                tile: CGRect(x: 0, y: 0, width: 800, height: 600), link: link(host)))
            window.placeDefaults = places
            guard window.restorePlace(others: []) else { return nil }
            return try XCTUnwrap(window.window).frame.minX - screen.minX
        }

        keep(70, at: "192.168.1.77")
        XCTAssertNil(try opens(at: "100.101.102.103"), "another PC by the name")
        keep(40, at: "192.168.1.20")
        XCTAssertEqual(try opens(at: "100.101.102.103"), 40)
        keep(50, at: "192.168.1.21")
        XCTAssertEqual(try opens(at: "100.101.102.103"), 50, "the latest")
        XCTAssertEqual(try opens(at: "192.168.1.20"), 40, "its own first")
        keep(60, at: "100.101.102.103")
        XCTAssertEqual(try opens(at: "100.101.102.103"), 60)
        XCTAssertEqual(try opens(at: "192.168.1.20"), 40, "left as it was")
    }

    /// An older SolStream made a launcher for each address: the one for the
    /// address in use is remade, not the first by name.
    func testTheLauncherAtThisAddressIsRemadeFirst() throws {
        let home = AppLink(host: "192.168.1.20", name: "Paint", path: #"C:\Paint.lnk"#)
        var away = home
        away.host = "100.101.102.103"
        let apps = folder.appendingPathComponent("apps", isDirectory: true)
        let first = try AppLauncher.make(home, icon: nil, opener: "x", in: apps)
        let second = try AppLauncher.make(away, icon: nil, opener: "x", in: apps)
        XCTAssertNotEqual(first.lastPathComponent, second.lastPathComponent, "not known as one PC yet")
        pair(home.host, "TEST-PC", old)
        pair(away.host, "TEST-PC", old)
        XCTAssertEqual(AppLauncher.destination(for: home, in: apps).lastPathComponent,
                       first.lastPathComponent)
        XCTAssertEqual(AppLauncher.destination(for: away, in: apps).lastPathComponent,
                       second.lastPathComponent)
    }

    /// Paired again at one address, a PC is not asked for again at another.
    func testAPCPairedAgainIsKnownAtItsOtherAddress() throws {
        pair("::1", "TEST-PC", old)
        pair("wifi.invalid", "TEST-PC", new)
        let host = ScriptedHost { [new] _, c in
            _ = c.greetAndAuthenticate(token: new, refusingFirst: true); Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start(); defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port); defer { agent.disconnect() }
        let done = expectation(description: "settled"); done.assertForOverFulfill = false
        var asked: String?
        agent.onState = { if case .needsToken(let h, let r) = $0 { asked = "\(h) rejected=\(r)"; done.fulfill() } }
        agent.onDisplays = { _ in done.fulfill() }
        agent.connect()
        wait(for: [done], timeout: 8)
        XCTAssertNil(asked, "asked although the token is held")
    }

    /// The token it no longer takes is not this PC's at any address, whether
    /// it was kept for this one or found by name.
    func testANewTokenIsThePCsAtEveryAddress() throws { try repaired(["::1", "wifi.invalid"]) }
    func testANewTokenReplacesTheOldOne() throws { try repaired(["::1"]) }
    func testANewTokenTypedAtANewAddressIsThePCs() throws { try repaired(["wifi.invalid", "lan.invalid"]) }
    private func repaired(_ hosts: [String]) throws {
        hosts.forEach { pair($0, "TEST-PC", old) }
        let host = ScriptedHost { [new] _, c in
            _ = c.greetAndAuthenticate(token: new, refusingFirst: true); Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start(); defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port); defer { agent.disconnect() }
        let shown = expectation(description: "displays")
        agent.onState = { [new] in if case .needsToken = $0 { agent.supplyToken(new) } }
        agent.onDisplays = { _ in shown.fulfill() }
        agent.connect()
        wait(for: [shown], timeout: 8)
        XCTAssertEqual(TokenStore.token(for: "::1"), new)
        XCTAssertEqual(TokenStore.token(forPCNamed: "TEST-PC"), new, "a new address would ask again")
        // It can have been another PC by that name that refused it, at an
        // address the router gave it: the first one's pairing still stands.
        for other in hosts where other != "::1" {
            XCTAssertEqual(TokenStore.token(for: other), old, "the only copy of another PC's pairing")
        }
    }

    /// Refused at one address, it is not a second PC at the others.
    func testTheRefusedTokenDoesNotHideTheNewOne() {
        for host in ["a.invalid", "b.invalid"] { pair(host, "TEST-PC", old) }
        pair("c.invalid", "TEST-PC", new)
        XCTAssertNil(TokenStore.token(forPCNamed: "TEST-PC"), "two PCs, for all this Mac knows")
        XCTAssertEqual(TokenStore.token(forPCNamed: "TEST-PC", besides: old), new)
    }
    /// Written over by the next pairing, every token in it was gone.
    private func loses(_ spoil: (URL) throws -> Void, _ mend: (URL) throws -> Void) throws {
        pair("desk.invalid", "DESK", old)
        let file = TokenStore.fileURL
        try spoil(file)
        relaunch()
        TokenStore.set(new, for: "laptop.invalid")
        try mend(file)
        relaunch()
        let kept = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { (try? String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8))?.contains(old) == true }
        XCTAssertFalse(kept.isEmpty, "no file holds DESK's token any more")
    }
    func testATokenFileThatCannotBeReadIsNotLost() throws {
        try loses({ try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: $0.path) },
                  { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: $0.path) })
        XCTAssertEqual(TokenStore.token(for: "desk.invalid"), old)
    }
    func testADamagedTokenFileIsKeptAside() throws {
        try loses({ u in var d = try Data(contentsOf: u); d.append(0x2c); try d.write(to: u) }, { _ in })
        XCTAssertEqual(TokenStore.token(for: "laptop.invalid"), new)
        // It holds tokens too, and goes with them.
        TokenStore.removeAll()
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasPrefix("pairing-tokens") }
        XCTAssertEqual(left, ["pairing-tokens.json"])
    }

    /// Asked for again after it was forgotten, the same token is kept.
    func testATokenTypedAgainAfterForgettingIsKept() throws {
        pair("::1", "TEST-PC", old)
        let lose = DispatchSemaphore(value: 0)
        let host = ScriptedHost { [old] index, c in
            _ = c.greetAndAuthenticate(token: old, refusingFirst: index == 1)
            if index == 0 { _ = lose.wait(timeout: .now() + 10); c.close() }
            else { Thread.sleep(forTimeInterval: 1) }
        }
        let port = try host.start(); defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port); defer { agent.disconnect() }
        let first = expectation(description: "first"), second = expectation(description: "second")
        var n = 0
        agent.onState = { [old] in if case .needsToken = $0 { agent.supplyToken(old) } }
        agent.onDisplays = { _ in n += 1; if n == 1 { first.fulfill() } else if n == 2 { second.fulfill() } }
        agent.connect()
        wait(for: [first], timeout: 8)
        TokenStore.removeAll()
        lose.signal()
        wait(for: [second], timeout: 12)
        relaunch()
        XCTAssertEqual(TokenStore.token(for: "::1"), old)
    }

    /// The address was OFFICE-PC's, and its only pairing.
    func testTypingAnotherPCsTokenKeepsThePairingThatWasThere() throws {
        pair("::1", "OFFICE-PC", old)
        let host = ScriptedHost { [new] _, c in
            _ = c.greetAndAuthenticate(token: new, refusingFirst: true); Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start(); defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port); defer { agent.disconnect() }
        let shown = expectation(description: "displays")
        agent.onState = { [new] in if case .needsToken = $0 { agent.supplyToken(new) } }
        agent.onDisplays = { _ in shown.fulfill() }
        agent.connect()
        wait(for: [shown], timeout: 8)
        XCTAssertEqual(TokenStore.token(for: "::1"), new)
        XCTAssertEqual(TokenStore.token(forPCNamed: "OFFICE-PC"), old, "OFFICE-PC's only pairing is gone")
    }

    func testARenamedPCIsForgottenAtEveryAddress() {
        pair("192.0.2.10", "DESKTOP-1A2B", old); pair("192.0.2.11", "DESKTOP-1A2B", old)
        TokenStore.setName("STUDIO", for: "192.0.2.10")   // the accept after the rename
        forget("192.0.2.10", "STUDIO")
        XCTAssertFalse(TokenStore.hasToken(for: "192.0.2.11"), "the PC just forgotten is still paired")
    }

    /// Forgotten while the PC was off, and then it was switched on.
    func testForgottenBeforeTheFirstAccept() throws {
        pair("::1", "TEST-PC", old)
        let go = DispatchSemaphore(value: 0)
        let host = ScriptedHost { [old] _, c in
            _ = go.wait(timeout: .now() + 10)
            _ = c.greetAndAuthenticate(token: old); Thread.sleep(forTimeInterval: 1)
        }
        let port = try host.start(); defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port); defer { agent.disconnect() }
        let shown = expectation(description: "displays")
        agent.onDisplays = { _ in shown.fulfill() }
        agent.connect()
        Thread.sleep(forTimeInterval: 0.3)
        TokenStore.removeAll()
        go.signal()
        wait(for: [shown], timeout: 8)
        XCTAssertNil(TokenStore.token(for: "::1"), "stored again")
    }

    /// One PC forgotten from its row, with its token kept for an address too that
    /// was paired before names were kept.
    func testForgetOneWithAnUnnamedAddress() throws {
        pair("::1", "TEST-PC", old)
        pair("wifi.invalid", nil, old)
        let lose = DispatchSemaphore(value: 0)
        let host = ScriptedHost { [old] index, c in
            _ = c.greetAndAuthenticate(token: old)
            if index == 0 { _ = lose.wait(timeout: .now() + 10); c.close() } else { Thread.sleep(forTimeInterval: 2) }
        }
        let port = try host.start(); defer { host.stop() }
        let agent = AgentConnection(host: "::1", port: port); defer { agent.disconnect() }
        let first = expectation(description: "first"), second = expectation(description: "second")
        var n = 0
        agent.onDisplays = { _ in n += 1; if n == 1 { first.fulfill() } else if n == 2 { second.fulfill() } }
        agent.connect()
        wait(for: [first], timeout: 8)
        forget("::1", "TEST-PC")
        XCTAssertNil(TokenStore.token(for: "::1"))
        lose.signal()
        wait(for: [second], timeout: 12)
        XCTAssertNil(TokenStore.token(for: "::1"), "stored again")
    }

    func testARenamedPCIsForgottenUnderAnotherSpelling() {
        pair("pc.local", "DESKTOP-1A2B", old); pair("192.0.2.11", "DESKTOP-1A2B", old)
        TokenStore.setName("STUDIO", for: "PC.local")
        forget("PC.local", "STUDIO")
        XCTAssertFalse(TokenStore.hasToken(for: "192.0.2.11"))
    }

    /// Damaged by an editor, which leaves a file of its own for all to read.
    func testTheDamagedFileIsPrivateAndGoesWithItsPC() throws {
        pair("192.0.2.10", "DESK", old)
        var data = try Data(contentsOf: TokenStore.fileURL)
        data.append(0x2c)
        try FileManager.default.removeItem(at: TokenStore.fileURL)
        try data.write(to: TokenStore.fileURL, options: .atomic)
        relaunch()
        XCTAssertFalse(TokenStore.hasToken(for: "192.0.2.10"))
        let aside = folder.appendingPathComponent("pairing-tokens.damaged.json")
        let mode = try FileManager.default.attributesOfItem(atPath: aside.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(try aside.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        pair("192.0.2.12", "OTHER", new)
        forget("192.0.2.12", "OTHER")
        XCTAssertTrue(FileManager.default.fileExists(atPath: aside.path), "nothing of OTHER's is in it")
        pair("192.0.2.10", "DESK", old)
        forget("192.0.2.10", "DESK")
        XCTAssertFalse(FileManager.default.fileExists(atPath: aside.path), "the token is still on the disk")
    }

    /// Another PC by its name refused its token, and so its other address was
    /// not known to be its own any longer.
    func testAPairingForgottenAfterANamesakeRefusedItIsForgottenEverywhere() {
        pair("a.invalid", "PC", old)
        pair("b.invalid", "PC", old)
        pair("c.invalid", "PC", new)
        TokenStore.retire(old, forPCNamed: "PC")
        TokenStore.forget(host: "a.invalid")
        XCTAssertFalse(TokenStore.hasToken(for: "a.invalid"))
        XCTAssertFalse(TokenStore.hasToken(for: "b.invalid"), "still paired at its other address")
        XCTAssertEqual(TokenStore.token(for: "c.invalid"), new)
    }

    /// Before it was paired again, there is no token to know its own by.
    func testADamagedFileGoesWithAPCForgottenBeforeItIsPairedAgain() throws {
        pair("a.invalid", "PC", old)
        var data = try Data(contentsOf: TokenStore.fileURL)
        data.append(0x2c)
        try data.write(to: TokenStore.fileURL)
        relaunch()
        XCTAssertFalse(TokenStore.hasToken(for: "a.invalid"))
        let damaged = folder.appendingPathComponent("pairing-tokens.damaged.json")
        TokenStore.forget(host: "other.invalid")
        XCTAssertTrue(FileManager.default.fileExists(atPath: damaged.path), "it says nothing of that PC")
        TokenStore.forget(host: "a.invalid")
        XCTAssertFalse(FileManager.default.fileExists(atPath: damaged.path), "its token is still on the disk")
    }

    /// Its address written another way there.
    func testADamagedFileGoesWithItsPCHoweverItsAddressIsWritten() throws {
        pair("Desk.local", "PC", old)
        var data = try Data(contentsOf: TokenStore.fileURL)
        data.append(0x2c)
        try data.write(to: TokenStore.fileURL)
        relaunch()
        let damaged = folder.appendingPathComponent("pairing-tokens.damaged.json")
        XCTAssertFalse(TokenStore.hasToken(for: "desk.local"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: damaged.path))
        TokenStore.forget(host: "desk.local")
        XCTAssertFalse(FileManager.default.fileExists(atPath: damaged.path))
    }

    /// Paired again since, it has another token there.
    func testADamagedFileGoesWithItsPCPairedAgainSince() throws {
        pair("a.invalid", "PC", old)
        var data = try Data(contentsOf: TokenStore.fileURL)
        data.append(0x2c)
        try data.write(to: TokenStore.fileURL)
        relaunch()
        pair("a.invalid", "PC", new)
        let damaged = folder.appendingPathComponent("pairing-tokens.damaged.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: damaged.path))
        TokenStore.forget(host: "a.invalid")
        XCTAssertFalse(FileManager.default.fileExists(atPath: damaged.path))
    }
}
