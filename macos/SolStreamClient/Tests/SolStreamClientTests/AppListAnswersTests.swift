import AppKit
import XCTest
@testable import AgentChannel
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
    private let patienceBefore = AppDelegate.appsPatience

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
        AppDelegate.appsPatience = patienceBefore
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

    /// The open windows can be streamed while the Start Menu is still read.
    func testTheOpenWindowsDoNotWaitForASlowStartMenu() throws {
        AppDelegate.appsPatience = 0.1
        let read = DispatchSemaphore(value: 0)
        defer { read.signal() }
        let list = try list { command in
            if command == "apps" { read.wait(); return Self.apps }
            return command == "windows" ? Self.windows : Self.refused
        }
        waitUntil("the windows are listed") { self.rows(in: list) == 1 }
        XCTAssertEqual(list.statusText, "1 window open · still listing the apps…")
        XCTAssertEqual(spinners(in: list), 1)
        read.signal()
        waitUntil("the apps are listed") { self.rows(in: list) == 2 }
        XCTAssertEqual(list.statusText, "1 window open · 1 app")
        XCTAssertEqual(spinners(in: list), 0)
    }

    /// A PC that gives no list is not one with nothing on it.
    func testNoAnswerIsNotAnEmptyPC() throws {
        let list = try list { _ in Self.refused }
        waitUntil("it is said") { list.failureShown != nil }
        XCTAssertTrue(list.statusText.contains("didn't send its list"), list.statusText)
        XCTAssertFalse(words(in: list).contains { $0.contains("no open windows") })
        XCTAssertEqual(spinners(in: list), 0)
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
