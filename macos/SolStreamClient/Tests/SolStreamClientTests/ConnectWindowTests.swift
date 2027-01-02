import AppKit
import Network
import XCTest
import DesignSystem
@testable import AgentChannel
@testable import SolStreamClient

/// The connect window's Tailscale line and what it says after Tailscale goes
/// on or off.
///
/// Built off screen and never shown, so there is no discovery; whether
/// Tailscale is on and whether a host answers are both stood in for, so
/// nothing here touches the network. Hosts are picked through the host row,
/// the way a person picks one.
final class ConnectWindowTests: XCTestCase {
    func testTheWindowResizesAtOnceUnderReduceMotion() {
        XCTAssertTrue(ConnectWindow.animatesResize(visible: true, reducesMotion: false))
        XCTAssertFalse(ConnectWindow.animatesResize(visible: true, reducesMotion: true))
        XCTAssertFalse(ConnectWindow.animatesResize(visible: false, reducesMotion: false))
    }

    private var directory: URL!
    /// The recent hosts, kept in this test's own folder: the standard
    /// defaults of a test run are shared by every test run on the Mac at
    /// the time, and a domain by name leaves a file behind in Preferences.
    private var defaults: UserDefaults!
    private var names: UserDefaults!

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("solstream-connect-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: directory.appendingPathComponent("defaults").path)
        // Paired, so no setup steps: a Mac that knows how this works.
        TokenStore.directoryOverride = directory
        names = TokenStore.namesDefaults
        TokenStore.namesDefaults = UserDefaults(
            suiteName: directory.appendingPathComponent("names").path)!
        for host in ["192.168.1.20", "192.168.1.21", "100.101.102.103"] {
            TokenStore.set("00112233445566778899aabbccddeeff", for: host)
        }
    }

    override func tearDown() {
        defaults = nil
        TokenStore.directoryOverride = nil
        TokenStore.namesDefaults = names
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    // MARK: - Helpers

    /// Stand-ins for the two readings, changeable as a test goes on.
    private final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var _tailscale: TailscaleStatus
        private var _answering: Set<String>
        private var _delays: [String: TimeInterval] = [:]
        private var _probes = 0

        init(tailscale: TailscaleStatus, answering: Set<String>) {
            _tailscale = tailscale
            _answering = answering
        }

        var tailscale: TailscaleStatus {
            get { lock.lock(); defer { lock.unlock() }; return _tailscale }
            set { lock.lock(); _tailscale = newValue; lock.unlock() }
        }

        var answering: Set<String> {
            get { lock.lock(); defer { lock.unlock() }; return _answering }
            set { lock.lock(); _answering = newValue; lock.unlock() }
        }

        /// How many probes have been sent. Counted off the main thread, where
        /// the probes run, and read on it.
        var probes: Int {
            lock.lock(); defer { lock.unlock() }; return _probes
        }

        /// The next probe of `host` takes this long, as a probe through a
        /// tunnel still waking does.
        func delayNext(_ host: String, by seconds: TimeInterval) {
            lock.lock(); _delays[host] = seconds; lock.unlock()
        }

        func reach(_ host: String) -> Bool {
            lock.lock()
            _probes += 1
            let answers = _answering.contains(host)
            let delay = _delays.removeValue(forKey: host)
            lock.unlock()
            if let delay { Thread.sleep(forTimeInterval: delay) }
            return answers
        }
    }

    private func makeWindow(_ world: World) throws -> (ConnectWindow, NSWindow) {
        let connect = ConnectWindow(onConnect: { _ in XCTFail("nothing here connects") },
                                    readTailscale: { world.tailscale },
                                    reach: { world.reach($0) },
                                    defaults: defaults)
        let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === connect })
        addTeardownBlock { connect.close() }
        return (connect, window)
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? {
        guard let view else { return nil }
        if let match = view as? T { return match }
        for child in view.subviews {
            if let match = find(type, in: child) { return match }
        }
        return nil
    }

    /// The Tailscale line's link: the one beside the line's words, not the
    /// setup guide's, which comes first.
    private func tailscaleLink(in window: NSWindow) -> LinkButton? {
        var found: LinkButton?
        func walk(_ view: NSView) {
            if found == nil, let row = view as? NSStackView,
               row.views.contains(where: { ($0 as? NSTextField)?.stringValue.contains("Tailscale") == true }) {
                found = row.views.lazy.compactMap { $0 as? LinkButton }.first
            }
            view.subviews.forEach(walk)
        }
        window.contentView.map(walk)
        return found
    }

    /// Every label the window is showing, joined, to look for words in.
    private func shown(in window: NSWindow) -> String {
        var found: [String] = []
        func walk(_ view: NSView) {
            if let field = view as? NSTextField, !field.isHiddenOrHasHiddenAncestor {
                found.append(field.stringValue)
            }
            view.subviews.forEach(walk)
        }
        window.contentView.map(walk)
        return found.joined(separator: "\n")
    }

    private func pick(_ host: String, in window: NSWindow) throws {
        let row = try XCTUnwrap(find(HostDropdown.self, in: window.contentView))
        row.onPick?(host)
    }

    /// Let the probe come back: it runs off the main thread and answers on it.
    private func waitUntil(_ timeout: TimeInterval = 2, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    private func becomeKey(_ connect: ConnectWindow, _ window: NSWindow) {
        connect.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
    }

    /// The gear opens Settings, as the menu and ⌘, do, before any PC is
    /// connected to.
    func testTheGearOpensSettings() throws {
        let (connect, _) = try makeWindow(World(tailscale: .missing, answering: []))
        let asked = expectation(forNotification: StreamSettings.openSettingsRequest, object: nil)
        XCTAssertEqual(connect.settingsButton.accessibilityLabel(), "Settings")
        connect.settingsButton.performClick(nil)
        wait(for: [asked], timeout: 1)
    }

    // MARK: - The Tailscale line

    /// A paired Mac without Tailscale, at home: the line's words come up
    /// when the PC does not answer and go when it does, and the buttons under
    /// them stay where they were throughout.
    func testTheButtonsStayPutWhateverTheProbeSays() throws {
        let world = World(tailscale: .missing, answering: ["192.168.1.21"])
        let (_, window) = try makeWindow(world)
        let words = try XCTUnwrap(TailscaleStatus.missing.advice?.words)
        let opened = window.frame
        XCTAssertFalse(shown(in: window).contains(words), "nothing to say while checking")

        try pick("192.168.1.20", in: window)
        waitUntil { self.shown(in: window).contains("Not answering") }
        XCTAssertTrue(shown(in: window).contains(words), "not answering: maybe away from home")
        XCTAssertEqual(window.frame, opened)

        try pick("192.168.1.21", in: window)
        waitUntil { self.shown(in: window).contains(ConnectHint.paired) }
        XCTAssertTrue(shown(in: window).contains(ConnectHint.paired))
        XCTAssertFalse(shown(in: window).contains(words), "answering: nothing to recommend")
        XCTAssertEqual(window.frame, opened)
    }

    /// With only Tailscale's command line there is no app to open, so the
    /// line says what to run and offers no link.
    func testTheCommandLineAloneGetsWordsAndNoLink() throws {
        let world = World(tailscale: .commandLineButOff(daemonRunning: true), answering: [])
        let (connect, window) = try makeWindow(world)
        try pick("192.168.1.20", in: window)
        waitUntil { self.shown(in: window).contains("Not answering") }
        XCTAssertTrue(shown(in: window).contains("sudo tailscale up"))
        let link = try XCTUnwrap(tailscaleLink(in: window))
        XCTAssertTrue(link.isHiddenOrHasHiddenAncestor)

        // With the app, the same line has its link: this is the line's own.
        world.tailscale = .installedButOff
        connect.networkChanged()
        XCTAssertTrue(shown(in: window).contains("Turn it on"))
        XCTAssertFalse(link.isHiddenOrHasHiddenAncestor)
        XCTAssertEqual(link.words, "Open Tailscale")
    }

    /// On Tailscale there is nothing to recommend, so the line takes no room.
    func testOnTailscaleTheLineTakesNoRoom() throws {
        let (_, without) = try makeWindow(World(tailscale: .missing, answering: []))
        let (_, with) = try makeWindow(World(tailscale: .connected(address: "100.88.1.4"), answering: []))
        XCTAssertLessThan(with.frame.height, without.frame.height)
    }

    // MARK: - Tailscale going on or off

    func testTailscaleComingUpOrGoingDownAsksATailscaleAddressAgain() throws {
        let world = World(tailscale: .connected(address: "100.88.1.4"), answering: ["100.101.102.103"])
        let (connect, window) = try makeWindow(world)
        try pick("100.101.102.103", in: window)
        waitUntil { self.shown(in: window).contains(ConnectHint.paired) }
        XCTAssertTrue(shown(in: window).contains(ConnectHint.paired))

        // Off, while the PC showed as answering: that answer came through a
        // tunnel that is gone, and a PC that answered is never asked again
        // by itself.
        world.tailscale = .installedButOff
        world.answering = []
        let before = world.probes
        becomeKey(connect, window)
        XCTAssertFalse(shown(in: window).contains("Reachable"), "the old answer is not kept")
        waitUntil { world.probes > before && self.shown(in: window).contains("Not answering") }
        XCTAssertGreaterThan(world.probes, before)
        XCTAssertTrue(shown(in: window).contains("turn Tailscale on on this Mac"))

        // On again: the window says it is checking, not that the PC is not
        // answering and should be looked at.
        world.tailscale = .connected(address: "100.88.1.4")
        world.answering = ["100.101.102.103"]
        becomeKey(connect, window)
        XCTAssertFalse(shown(in: window).contains("Not answering"))
        XCTAssertTrue(shown(in: window).contains("Checking"))
        waitUntil { self.shown(in: window).contains(ConnectHint.paired) }
        XCTAssertTrue(shown(in: window).contains(ConnectHint.paired))
    }

    /// Tailscale going down with the window still key -- switched off from
    /// its menu-bar item, or dropped by itself -- changes the network, and a
    /// Tailscale address that answered through it is asked again.
    func testTailscaleGoingDownIsNoticedWithoutTheWindowComingForward() throws {
        let world = World(tailscale: .connected(address: "100.88.1.4"), answering: ["100.101.102.103"])
        let (connect, window) = try makeWindow(world)
        try pick("100.101.102.103", in: window)
        waitUntil { self.shown(in: window).contains(ConnectHint.paired) }
        XCTAssertTrue(shown(in: window).contains(ConnectHint.paired))

        world.tailscale = .installedButOff
        world.answering = []
        let before = world.probes
        connect.networkChanged()
        XCTAssertFalse(shown(in: window).contains("Reachable"), "the old answer is not kept")
        waitUntil { world.probes > before && self.shown(in: window).contains("Not answering") }
        XCTAssertGreaterThan(world.probes, before)
        XCTAssertTrue(shown(in: window).contains("turn Tailscale on on this Mac"))
    }

    /// A change from a monitor the window no longer has -- one cancelled
    /// as the window closed, on its way to the main thread all the same --
    /// is not taken.
    func testAChangeFromAMonitorTheWindowNoLongerHasIsNotTaken() throws {
        let world = World(tailscale: .connected(address: "100.88.1.4"), answering: ["100.101.102.103"])
        let (connect, window) = try makeWindow(world)
        try pick("100.101.102.103", in: window)
        waitUntil { self.shown(in: window).contains(ConnectHint.paired) }

        world.tailscale = .installedButOff
        world.answering = []
        let before = world.probes
        connect.pathChanged(from: NWPathMonitor())
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(world.probes, before)
        XCTAssertTrue(shown(in: window).contains(ConnectHint.paired))

        // The same change through the window's own way in is taken.
        connect.networkChanged()
        waitUntil { world.probes > before }
        XCTAssertGreaterThan(world.probes, before)
    }

    /// Another tailnet, chosen from Tailscale's menu: Tailscale stays on
    /// throughout, with another address, and a PC that answered on the old
    /// tailnet is asked again.
    func testSwitchingTailnetsAsksATailscaleAddressAgain() throws {
        let world = World(tailscale: .connected(address: "100.88.1.4"), answering: ["100.101.102.103"])
        let (connect, window) = try makeWindow(world)
        try pick("100.101.102.103", in: window)
        waitUntil { self.shown(in: window).contains(ConnectHint.paired) }
        XCTAssertTrue(shown(in: window).contains(ConnectHint.paired))

        world.tailscale = .connected(address: "100.77.5.6")
        world.answering = []
        let before = world.probes
        connect.networkChanged()
        XCTAssertFalse(shown(in: window).contains("Reachable"), "the old tailnet's answer is not kept")
        waitUntil { world.probes > before && self.shown(in: window).contains("Not answering") }
        XCTAssertGreaterThan(world.probes, before)
    }

    /// The host list open, with an address half typed into it, when
    /// Tailscale comes up: the address stays where it was.
    func testANetworkChangeLeavesAnAddressBeingTyped() throws {
        let world = World(tailscale: .installedButOff, answering: [])
        let (connect, _) = try makeWindow(world)
        let list = try XCTUnwrap(connect.openDropdownForTesting())
        let field = try XCTUnwrap(find(DS.Field.self, in: list.contentView))
        list.makeFirstResponder(field)
        field.currentEditor()?.insertText("100.101.")

        world.tailscale = .connected(address: "100.88.1.4")
        connect.networkChanged()
        let now = try XCTUnwrap(find(DS.Field.self, in: connect.openDropdownForTesting()?.contentView))
        XCTAssertEqual(now.stringValue, "100.101.")
        XCTAssertNotNil(now.currentEditor(), "still being typed into")
    }

    /// A probe already under way when Tailscale came up answers for the
    /// tunnel as it was, after the fresh probe has answered for it as it is.
    /// The older answer is dropped.
    func testAnAnswerFromBeforeTailscaleCameUpIsDropped() throws {
        let world = World(tailscale: .installedButOff, answering: [])
        let (connect, window) = try makeWindow(world)
        world.delayNext("100.101.102.103", by: 0.6)
        try pick("100.101.102.103", in: window)
        // The slow probe is under way.
        waitUntil { world.probes > 0 }
        XCTAssertEqual(world.probes, 1)

        world.tailscale = .connected(address: "100.88.1.4")
        world.answering = ["100.101.102.103"]
        becomeKey(connect, window)
        waitUntil { self.shown(in: window).contains(ConnectHint.paired) }
        // Long enough for the slow probe to have come back.
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        XCTAssertTrue(shown(in: window).contains(ConnectHint.paired))
        XCTAssertFalse(shown(in: window).contains("Not answering"))
    }

    /// A probe sent after Tailscale came up answers for the tunnel as it is,
    /// however late the window's own reading of Tailscale is by the time the
    /// answer comes back. That answer is kept, not taken for one from before
    /// and asked for again.
    func testAnAnswerFromAfterTailscaleCameUpIsKept() throws {
        let world = World(tailscale: .installedButOff, answering: [])
        let (_, window) = try makeWindow(world)
        // Up since the window last looked, and the probe slow enough for
        // the window's reading to be due again when it answers.
        world.tailscale = .connected(address: "100.88.1.4")
        world.answering = ["100.101.102.103"]
        world.delayNext("100.101.102.103", by: 3.2)
        try pick("100.101.102.103", in: window)
        waitUntil(5) { self.shown(in: window).contains(ConnectHint.paired) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertTrue(shown(in: window).contains(ConnectHint.paired))
        XCTAssertEqual(world.probes, 1)
    }

    /// Wake sends its packet again until the PC answers, another PC is picked
    /// or the window closes: none of those leaves it waking a PC nobody is
    /// waiting for.
    func testAWakeIsSentAgainOnlyWhileItIsWaitedFor() throws {
        let network = in_addr_t(inet_addr("192.168.1.255"))
        for ending in ["answers", "another PC", "closed"] {
            let world = World(tailscale: .missing, answering: ["192.168.1.21"])
            WakeOnLAN.setTargets([.init(mac: "0A:1B:C2:00:FF:09", broadcast: "192.168.1.255")],
                                 for: "192.168.1.20", in: defaults)
            let (connect, window) = try makeWindow(world)
            connect.interfaceBroadcasts = { [network] }
            var sent = 0
            connect.sendWake = { _ in sent += 1; return true }
            try pick("192.168.1.20", in: window)
            waitUntil { !connect.wakeButton.isHidden }
            XCTAssertFalse(connect.wakeButton.isHidden)
            connect.wakeButton.performClick(nil)
            XCTAssertEqual(sent, 1, ending)
            XCTAssertNotNil(connect.wakeCall, ending)
            XCTAssertTrue(shown(in: window).contains("Waking…"), "the row says so too")
            XCTAssertFalse(shown(in: window).contains("Not answering"))
            switch ending {
            case "answers":
                world.answering.insert("192.168.1.20")
                // Picked again, it is asked again, and keeps its wake till then.
                try pick("192.168.1.20", in: window)
                XCTAssertNotNil(connect.wakeCall)
                waitUntil { connect.wakeCall == nil }
            case "another PC": try pick("192.168.1.21", in: window)
            default: connect.close()
            }
            XCTAssertNil(connect.wakeCall, ending)
        }
        // Sent to a network this Mac isn't on, or one given new addresses:
        // repeated too. And Connect pressed meanwhile takes it along.
        var asked: [String] = []
        let connect = ConnectWindow(onConnect: { asked.append($0) }, readTailscale: { .missing },
                                    reach: { _ in false }, defaults: defaults)
        let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === connect })
        addTeardownBlock { connect.close() }
        var handed: WakeCall?
        var mayBeWaking = true
        connect.onStillWaking = { (handed, mayBeWaking) = ($0, $1) }
        connect.interfaceBroadcasts = { [in_addr_t(inet_addr("10.0.0.255"))] }
        connect.sendWake = { _ in true }
        try pick("192.168.1.20", in: window)
        waitUntil { !connect.wakeButton.isHidden }
        connect.wakeButton.performClick(nil)
        XCTAssertNotNil(connect.wakeCall)
        connect.connectButton.performClick(nil)
        XCTAssertEqual(asked, ["192.168.1.20"])
        XCTAssertNotNil(handed, "Connect ended the wake")
        XCTAssertFalse(mayBeWaking, "not on its network, as far as this Mac knows")
        XCTAssertNil(connect.wakeCall)
    }

    /// The update notice is read whole with every button there is, and costs
    /// the window no height.
    func testTheUpdateNoticeHasRoomBesideAnyButtons() throws {
        let (connect, window) = try makeWindow(World(tailscale: .missing, answering: []))
        let content = try XCTUnwrap(window.contentView)
        window.layoutIfNeeded()
        let height = content.fittingSize.height
        connect.wakeButton.isHidden = false
        connect.connectButton.title = "Pair & Connect"
        connect.showUpdate("12.10.10")
        window.layoutIfNeeded()
        let notice = connect.updateNotice
        XCTAssertFalse(notice.isHidden)
        XCTAssertGreaterThanOrEqual(notice.frame.width, notice.intrinsicContentSize.width.rounded(.down))
        func place(_ view: NSView) -> NSRect { view.convert(view.bounds, to: content) }
        XCTAssertTrue(content.bounds.contains(place(notice)))
        for button in [connect.settingsButton, connect.wakeButton, connect.connectButton] {
            XCTAssertFalse(place(button).intersects(place(notice)))
        }
        XCTAssertEqual(content.fittingSize.height, height)
        XCTAssertTrue(window.initialFirstResponder is HostDropdown, "the keyboard starts at the notice")
        connect.showUpdate(nil)
        XCTAssertTrue(notice.isHidden)
    }

    /// Connect pressed while the PC may still be waking says that it may.
    func testConnectSaysThePCMayBeWaking() throws {
        WakeOnLAN.setTargets([.init(mac: "0A:1B:C2:00:FF:09", broadcast: "192.168.1.255")],
                             for: "192.168.1.20", in: defaults)
        let connect = ConnectWindow(onConnect: { _ in }, readTailscale: { .missing },
                                    reach: { _ in false }, defaults: defaults)
        let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === connect })
        addTeardownBlock { connect.close() }
        connect.interfaceBroadcasts = { [in_addr_t(inet_addr("192.168.1.255"))] }
        connect.sendWake = { _ in true }
        var handed: Bool?
        connect.onStillWaking = { handed = $1 }
        try pick("192.168.1.20", in: window)
        waitUntil { !connect.wakeButton.isHidden }
        connect.wakeButton.performClick(nil)
        connect.connectButton.performClick(nil)
        XCTAssertEqual(handed, true)
    }

    /// Refused, the PC is awake, whatever Wake was pressed for: the wake ends,
    /// and Connect takes none along. With something else known to be wrong the
    /// PC is not said to be waking either, but the wake goes on.
    func testNothingElseWrongIsCalledWaking() throws {
        for (host, answer, says) in [
            ("192.168.1.20", ConnectWindow.Reach.refused, "SolStream not running"),
            ("192.168.1.20", .unknownName, "Name not found"),
            ("192.168.1.20", .ipv6Only, "IPv6 only"),
            ("100.101.102.103", .silent, "Not answering"),
        ] {
            WakeOnLAN.setTargets([.init(mac: "0A:1B:C2:00:FF:09", broadcast: "192.168.1.255")],
                                 for: host, in: defaults)
            let now = Answer()
            let connect = ConnectWindow(onConnect: { _ in }, readTailscale: { .missing },
                                        ask: { _ in now.value }, defaults: defaults)
            let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === connect })
            addTeardownBlock { connect.close() }
            connect.interfaceBroadcasts = { [in_addr_t(inet_addr("192.168.1.255"))] }
            connect.sendWake = { _ in true }
            var handed: Bool?
            connect.onStillWaking = { handed = $1 }
            try pick(host, in: window)
            waitUntil { !connect.wakeButton.isHidden }
            connect.wakeButton.performClick(nil)
            XCTAssertNotNil(connect.wakeCall)
            now.value = answer
            try pick(host, in: window)
            waitUntil { self.shown(in: window).contains(says) }
            XCTAssertTrue(shown(in: window).contains(says))
            XCTAssertFalse(shown(in: window).contains("Waking"), says)
            connect.connectButton.performClick(nil)
            XCTAssertEqual(handed, answer == .refused ? nil : false, says)
        }
    }

    /// The PC shown gives way to another that was found: the wake was the
    /// first one's, and ends with it.
    func testAnotherPCFoundIsNotTheOneWaking() throws {
        defaults.set("192.168.1.20", forKey: "SolStream.lastHost")
        WakeOnLAN.setTargets([.init(mac: "0A:1B:C2:00:FF:09", broadcast: "192.168.1.255")],
                             for: "192.168.1.20", in: defaults)
        let world = World(tailscale: .missing, answering: [])
        let (connect, window) = try makeWindow(world)
        connect.interfaceBroadcasts = { [in_addr_t(inet_addr("192.168.1.255"))] }
        connect.sendWake = { _ in true }
        connect.probeForTesting()
        waitUntil(5) { !connect.wakeButton.isHidden }
        connect.wakeButton.performClick(nil)
        XCTAssertTrue(shown(in: window).contains("Waking…"))
        connect.found([DiscoveredHost(name: "BETA", address: "192.168.1.21")])
        XCTAssertTrue(shown(in: window).contains("BETA"))
        XCTAssertNil(connect.wakeCall)
        waitUntil { self.shown(in: window).contains("Not answering") }
        XCTAssertFalse(shown(in: window).contains("Waking"))
    }

    /// What the PC gives every probe, asked for off the main thread.
    private final class Answer: @unchecked Sendable {
        private let lock = NSLock()
        private var held = ConnectWindow.Reach.silent
        var value: ConnectWindow.Reach {
            get { lock.lock(); defer { lock.unlock() }; return held }
            set { lock.lock(); held = newValue; lock.unlock() }
        }
    }

    /// Closed -- Connect pressed, say -- the window takes no more answers:
    /// one already on its way is dropped, and the address is not
    /// remembered by it.
    func testAClosedWindowTakesNoAnswer() throws {
        let world = World(tailscale: .connected(address: "100.88.1.4"), answering: ["100.101.102.103"])
        let (connect, window) = try makeWindow(world)
        world.delayNext("100.101.102.103", by: 0.4)
        try pick("100.101.102.103", in: window)
        waitUntil { world.probes > 0 }
        connect.close()
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        XCTAssertFalse(shown(in: window).contains("Reachable"))
        XCTAssertNil(defaults.object(forKey: "SolStream.recentHosts"))
    }

    /// A search of the other paired addresses, still out when the window
    /// closes -- Connect pressed meanwhile -- takes no answer: the address
    /// last used stays the one remembered, and nothing more is sent.
    func testARouteSearchOutAtCloseTakesNoAnswer() throws {
        defaults.set("192.168.1.21", forKey: "SolStream.lastHost")
        defaults.set(["192.168.1.21", "100.101.102.103"], forKey: "SolStream.recentHosts")
        let world = World(tailscale: .connected(address: "100.88.1.4"), answering: ["100.101.102.103"])
        world.delayNext("100.101.102.103", by: 0.5)
        let (connect, window) = try makeWindow(world)
        connect.probeForTesting()
        // The remembered address fails, and the search for another is out.
        waitUntil { world.probes >= 2 }
        XCTAssertEqual(world.probes, 2)

        connect.close()
        RunLoop.main.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(defaults.string(forKey: "SolStream.lastHost"), "192.168.1.21")
        XCTAssertEqual(defaults.stringArray(forKey: "SolStream.recentHosts"),
                       ["192.168.1.21", "100.101.102.103"])
        XCTAssertFalse(shown(in: window).contains("Reachable"))
        XCTAssertEqual(world.probes, 2)
    }

    /// Tailscale changing under an address on the home network says nothing
    /// new about it once it has answered, so it is not asked again.
    func testAHomeAddressThatAnsweredIsNotAskedAgain() throws {
        let world = World(tailscale: .connected(address: "100.88.1.4"), answering: ["192.168.1.21"])
        let (connect, window) = try makeWindow(world)
        try pick("192.168.1.21", in: window)
        waitUntil { self.shown(in: window).contains(ConnectHint.paired) }
        let probes = world.probes

        world.tailscale = .installedButOff
        becomeKey(connect, window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(world.probes, probes)
        XCTAssertTrue(shown(in: window).contains(ConnectHint.paired))
    }

    // MARK: - An answer that has grown old

    /// A PC that answered and has since gone to sleep: coming back to the
    /// window asks it again, and it goes on saying what it said until then.
    func testAPCThatAnsweredIsAskedAgainOnComingBack() throws {
        let world = World(tailscale: .missing, answering: ["192.168.1.21"])
        let (connect, window) = try makeWindow(world)
        try pick("192.168.1.21", in: window)
        waitUntil { self.shown(in: window).contains(ConnectHint.paired) }

        world.answering = []
        connect.answerHoldsFor = 0
        becomeKey(connect, window)
        XCTAssertTrue(shown(in: window).contains(ConnectHint.paired), "no flicker while asked")
        waitUntil { self.shown(in: window).contains("Not answering") }
        XCTAssertTrue(shown(in: window).contains("Not answering"))
    }

    /// The network changing is a reason to ask by itself, however fresh the
    /// answer; how it was as the window opened is not a change.
    func testANetworkChangeAsksAgainAtOnce() throws {
        let world = World(tailscale: .missing, answering: ["192.168.1.21"])
        let (connect, window) = try makeWindow(world)
        try pick("192.168.1.21", in: window)
        waitUntil { self.shown(in: window).contains(ConnectHint.paired) }
        world.answering = []
        let probes = world.probes
        connect.networkChanged(asIs: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(world.probes, probes)
        connect.networkChanged()
        waitUntil { self.shown(in: window).contains("Not answering") }
        XCTAssertTrue(shown(in: window).contains("Not answering"))
    }

    /// Two paired PCs, and the one on show goes to sleep: it stays the one on
    /// show, to be woken, rather than turn into the other. Heard from no more
    /// is what has it asked.
    func testAPCThatFellAsleepIsNotSwappedForAnother() throws {
        TokenStore.setName("ALPHA", for: "192.168.1.20")
        TokenStore.setName("BETA", for: "192.168.1.21")
        let alpha = DiscoveredHost(name: "ALPHA", address: "192.168.1.20")
        let beta = DiscoveredHost(name: "BETA", address: "192.168.1.21")
        let world = World(tailscale: .missing, answering: ["192.168.1.20", "192.168.1.21"])
        let (connect, window) = try makeWindow(world)
        connect.answerHoldsFor = 0
        connect.found([alpha])
        waitUntil { self.shown(in: window).contains(ConnectHint.paired) }
        defaults.set(["192.168.1.20", "192.168.1.21"], forKey: "SolStream.recentHosts")

        world.answering = ["192.168.1.21"]
        connect.found([beta])
        waitUntil { self.shown(in: window).contains("Not answering") }
        connect.found([beta])
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(shown(in: window).contains("ALPHA"))
        XCTAssertTrue(shown(in: window).contains("Not answering"))

        // At a new address of its own, it is that PC.
        world.answering = ["192.168.1.21", "192.168.1.40"]
        connect.found([beta, DiscoveredHost(name: "ALPHA", address: "192.168.1.40")])
        waitUntil { self.shown(in: window).contains("192.168.1.40") }
        XCTAssertTrue(shown(in: window).contains("192.168.1.40"))
    }

    /// The same for one the window found by itself at its other address.
    func testAPCFoundAtItsOtherAddressIsNotSwappedEither() throws {
        TokenStore.setName("ALPHA", for: "192.168.1.20")
        TokenStore.setName("ALPHA", for: "100.101.102.103")
        TokenStore.setName("BETA", for: "192.168.1.21")
        defaults.set(["192.168.1.20", "100.101.102.103", "192.168.1.21"],
                     forKey: "SolStream.recentHosts")
        let world = World(tailscale: .connected(address: "100.88.1.4"),
                          answering: ["100.101.102.103"])
        let (connect, window) = try makeWindow(world)
        connect.answerHoldsFor = 0
        connect.scheduleProbe()
        waitUntil(5) { self.shown(in: window).contains(ConnectHint.paired) }
        XCTAssertTrue(shown(in: window).contains("100.101.102.103"))

        world.answering = ["192.168.1.21"]
        becomeKey(connect, window)
        waitUntil(5) { self.shown(in: window).contains("Not answering") }
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertTrue(shown(in: window).contains("ALPHA"))
        XCTAssertFalse(shown(in: window).contains("Reachable"))
    }

    // MARK: - A PC by its name

    /// The name a PC was paired under is shown for its address, in the row
    /// and in the list, with discovery saying nothing.
    func testAPairedPCIsShownByItsName() throws {
        TokenStore.setName("STUDIO-PC", for: "192.168.1.20")
        defaults.set(["192.168.1.20", "192.168.1.21"], forKey: "SolStream.recentHosts")
        let (_, window) = try makeWindow(World(tailscale: .missing, answering: ["192.168.1.20"]))
        try pick("192.168.1.20", in: window)
        waitUntil { self.shown(in: window).contains(ConnectHint.paired) }
        XCTAssertTrue(shown(in: window).contains("STUDIO-PC"))
        XCTAssertTrue(shown(in: window).contains("192.168.1.20"), "and its address")
        let items = try XCTUnwrap(find(HostDropdown.self, in: window.contentView)).items
        XCTAssertEqual(items.first { $0.address == "192.168.1.20" }?.name, "STUDIO-PC")
        XCTAssertNil(items.first { $0.address == "192.168.1.21" }?.name)
    }

    /// A bare name the network does not know is tried as macOS can look it
    /// up, and that form is the one kept.
    func testABareNameIsTriedWithLocal() throws {
        let connect = ConnectWindow(onConnect: { _ in }, readTailscale: { .missing },
                                    ask: { $0 == "studio-pc.local" ? .open : .unknownName },
                                    defaults: defaults)
        addTeardownBlock { connect.close() }
        let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === connect })
        try pick("studio-pc", in: window)
        waitUntil { self.shown(in: window).contains("studio-pc.local") }
        XCTAssertTrue(shown(in: window).contains("studio-pc.local"))
        XCTAssertTrue(shown(in: window).contains("Not paired"))
    }

    /// Connect pressed before the PC has answered waits for the form of the
    /// name that works, and not at all for one that leads nowhere.
    func testConnectWaitsToLearnHowABareNameIsFound() throws {
        for found in [true, false] {
            var connected: [String] = []
            let connect = ConnectWindow(onConnect: { connected.append($0) }, readTailscale: { .missing },
                                        ask: {
                                            Thread.sleep(forTimeInterval: 0.2)
                                            return found && $0 == "studio-pc.local" ? .open : .unknownName
                                        }, defaults: defaults)
            addTeardownBlock { connect.close() }
            let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === connect })
            try pick("studio-pc", in: window)
            let button = try XCTUnwrap(self.button("Connect", in: window))
            button.performClick(nil)
            XCTAssertEqual(connected, [])
            XCTAssertFalse(button.isEnabled)
            waitUntil { found ? !connected.isEmpty : button.isEnabled }
            XCTAssertEqual(connected, found ? ["studio-pc.local"] : [])
            if !found { XCTAssertTrue(shown(in: window).contains("Name not found")) }
        }
    }

    private func button(_ title: String, in window: NSWindow) -> DS.Button? {
        var match: DS.Button?
        func walk(_ view: NSView) {
            if let button = view as? DS.Button, button.title == title { match = button }
            view.subviews.forEach(walk)
        }
        window.contentView.map(walk)
        return match
    }

    /// Paired under the bare name, it is still paired under the other.
    func testABareNamesPairingIsKept() throws {
        TokenStore.set("00112233445566778899aabbccddeeff", for: "studio-pc")
        TokenStore.setName("STUDIO-PC", for: "studio-pc")
        let connect = ConnectWindow(onConnect: { _ in }, readTailscale: { .missing },
                                    ask: { $0 == "studio-pc.local" ? .open : .unknownName },
                                    defaults: defaults)
        addTeardownBlock { connect.close() }
        let window = try XCTUnwrap(NSApp.windows.first { $0.delegate === connect })
        try pick("studio-pc", in: window)
        waitUntil { self.shown(in: window).contains(ConnectHint.paired) }
        XCTAssertTrue(shown(in: window).contains(ConnectHint.paired))
        XCTAssertEqual(TokenStore.name(for: "studio-pc.local"), "STUDIO-PC")
    }

    /// A PC answering on the network is found by its name, typed.
    func testATypedNameIsThePCOnTheNetwork() throws {
        let (connect, window) = try makeWindow(World(tailscale: .missing, answering: ["192.168.1.21"]))
        connect.found([DiscoveredHost(name: "STUDIO-PC", address: "192.168.1.21"),
                       DiscoveredHost(name: "DEN-PC", address: "192.168.1.77")])
        try pick("studio-pc", in: window)
        waitUntil { self.shown(in: window).contains(ConnectHint.paired) }
        XCTAssertTrue(shown(in: window).contains("192.168.1.21"))
    }

    func testWhatABareNameIs() {
        XCTAssertTrue(ConnectWindow.isBareName("STUDIO-PC"))
        for other in ["", "192.168.1.20", "studio.local", "fe80::1", "studio:47630"] {
            XCTAssertFalse(ConnectWindow.isBareName(other), other)
        }
    }

    /// Bare ⌘W closes the connect window on any keyboard layout and with Caps
    /// Lock on; modified shortcuts, ⌘Q, and bare ⌘W while a sheet is attached
    /// are left alone.
    func testCommandWClosesConnectWindowOnAnyLayoutAndRespectsSheets() throws {
        final class CloseSpy: NSObject, NSWindowDelegate {
            var attempts = 0
            func windowShouldClose(_ sender: NSWindow) -> Bool {
                attempts += 1
                return false
            }
        }
        let (connect, window) = try makeWindow(World(tailscale: .missing, answering: []))
        let spy = CloseSpy()
        window.delegate = spy
        defer { window.delegate = connect }

        func key(_ characters: String, keyCode: UInt16,
                 _ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                           timestamp: 0, windowNumber: window.windowNumber,
                                           context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters,
                                           isARepeat: false, keyCode: keyCode))
        }

        XCTAssertTrue(window.performKeyEquivalent(with: try key("w", keyCode: 13, .command)))
        XCTAssertTrue(window.performKeyEquivalent(with: try key("W", keyCode: 13, [.command, .capsLock])))
        XCTAssertTrue(window.performKeyEquivalent(with: try key("ц", keyCode: 13, .command)),
                      "Cyrillic: the W key types ц")
        XCTAssertEqual(spy.attempts, 3)

        XCTAssertFalse(window.performKeyEquivalent(with: try key("w", keyCode: 13, [.command, .option])))
        XCTAssertFalse(window.performKeyEquivalent(with: try key("w", keyCode: 13, [.command, .control])))
        XCTAssertFalse(window.performKeyEquivalent(with: try key("w", keyCode: 13, [.command, .shift])))
        XCTAssertFalse(window.performKeyEquivalent(with: try key("q", keyCode: 12, .command)))
        XCTAssertEqual(spy.attempts, 3)

        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
                             styleMask: [.titled], backing: .buffered, defer: false)
        window.beginSheet(sheet)
        defer { window.endSheet(sheet) }
        XCTAssertFalse(window.performKeyEquivalent(with: try key("w", keyCode: 13, .command)),
                       "bare ⌘W must not close the window while a sheet is attached")
        XCTAssertEqual(spy.attempts, 3)
    }
}

/// What the recent list keeps when it is full.
final class RecentHostsTests: XCTestCase {
    func testATailscaleAddressOutlastsHomeAddresses() {
        let hosts = ["192.168.1.24", "192.168.1.23", "192.168.1.22", "192.168.1.21",
                     "192.168.1.20", "100.101.102.103"]
        XCTAssertEqual(ConnectWindow.kept(hosts, limit: 5),
                       ["192.168.1.24", "192.168.1.23", "192.168.1.22", "192.168.1.21",
                        "100.101.102.103"])
    }

    func testTheMostRecentStaysFirstAndAShortListIsKeptWhole() {
        XCTAssertEqual(ConnectWindow.kept(["a", "b"], limit: 5), ["a", "b"])
        let tailnet = ["pc.tailnet.ts.net", "100.1.1.1", "100.1.1.2", "100.1.1.3",
                       "100.1.1.4", "100.1.1.5"]
        XCTAssertEqual(ConnectWindow.kept(tailnet, limit: 5), Array(tailnet.prefix(5)),
                       "nothing local to give up")
    }
}
