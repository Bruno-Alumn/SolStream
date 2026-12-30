import XCTest
@testable import AgentChannel
@testable import SolStreamClient

/// Files between the Mac and the PC over a connection that drops, moves to
/// another address, or a file that is still being written.
final class FileTransferTests: XCTestCase {
    /// As a host after 2.9.0 gives them out.
    private static let number: UInt64 = 13_400_000_000_000
    private var folder: URL!
    private var received: URL!
    private let namesBefore = TokenStore.namesDefaults

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("solstream-transfer-\(UUID().uuidString)", isDirectory: true)
        received = folder.appendingPathComponent("received", isDirectory: true)
        try FileManager.default.createDirectory(at: received, withIntermediateDirectories: true)
        FileReceiver.folderOverride = received
        TokenStore.directoryOverride = folder
        TokenStore.namesDefaults = try XCTUnwrap(
            UserDefaults(suiteName: folder.appendingPathComponent("names").path))
        AgentConnection.clientIDDefaultsOverride = try XCTUnwrap(
            UserDefaults(suiteName: folder.appendingPathComponent("defaults").path))
    }

    override func tearDown() {
        FileReceiver.folderOverride = nil
        AgentConnection.clientIDDefaultsOverride = nil
        TokenStore.directoryOverride = nil
        TokenStore.namesDefaults = namesBefore
        try? FileManager.default.removeItem(at: folder)
    }

    /// Three parts of a file, and the offsets asked for.
    private final class Offered {
        private let lock = NSLock()
        private var asked: [Int] = []
        let body = Data((0..<3000).map { UInt8(truncatingIfNeeded: $0 / 7) })
        var offsets: [Int] { lock.withLock { asked } }

        func answer(_ request: [String: Any]) -> String {
            guard let offset = request["offset"] as? Int, request["cancel"] == nil else {
                return #"{"type":"download","ok":false}"#
            }
            lock.withLock { asked.append(offset) }
            let part = body[offset..<min(offset + 1000, body.count)]
            return #"{"type":"download","ok":true,"total":\#(body.count),"offset":\#(offset),"#
                + #""data":"\#(part.base64EncodedString())"}"#
        }
    }

    /// Answers `cmd`s until the connection ends or `answer` gives nil, which
    /// closes it.
    private static func serve(_ connection: ScriptedConnection, _ answer: ([String: Any]) -> String?) {
        connection.greetWithoutAuth()
        while let request = ScriptedHost.json(connection.readLine(timeout: 30)) {
            guard let reply = request["cmd"] as? String == "ping" ? #"{"type":"pong"}"# : answer(request) else {
                return connection.close()
            }
            connection.send(reply)
        }
    }

    private func connected(to port: UInt16) -> AgentConnection {
        let agent = AgentConnection(host: "::1", port: port)
        let greeted = expectation(description: "greeted")
        greeted.assertForOverFulfill = false
        agent.onDisplays = { _ in greeted.fulfill() }
        agent.connect()
        wait(for: [greeted], timeout: 10)
        return agent
    }

    /// Each connection carries one part and is gone before the next: the file
    /// goes on where it was, and comes whole.
    func testAFileGoesOnWhereTheConnectionDropped() throws {
        let offered = Offered()
        let host = ScriptedHost { _, connection in
            var parts = 0
            Self.serve(connection) { request in
                guard request["cmd"] as? String == "download" else { return #"{"ok":false}"# }
                parts += 1
                return parts == 1 ? offered.answer(request) : nil
            }
        }
        let port = try host.start(); defer { host.stop() }
        let agent = connected(to: port); defer { agent.disconnect() }
        let receiver = FileReceiver(agent: agent)
        let arrived = expectation(description: "arrived")
        var report = ""
        receiver.onReport = { report = $0; arrived.fulfill() }
        receiver.receive(.init(id: Self.number, name: "film.mov", size: Int64(offered.body.count)))
        wait(for: [arrived], timeout: 40)
        XCTAssertTrue(report.hasPrefix("film.mov arrived"), report)
        XCTAssertEqual(offered.offsets, [0, 1000, 2000], "parts were fetched again")
        XCTAssertEqual(try Data(contentsOf: received.appendingPathComponent("film.mov")), offered.body)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: received.path), ["film.mov"])
    }

    /// A part file swept away meanwhile is no reason to lose the file.
    func testAFileWhosePartIsGoneStartsAgain() throws {
        let offered = Offered()
        let host = ScriptedHost { _, connection in
            Self.serve(connection) { $0["cmd"] as? String == "download" ? offered.answer($0) : #"{"ok":false}"# }
        }
        let port = try host.start(); defer { host.stop() }
        let agent = connected(to: port); defer { agent.disconnect() }
        let receiver = FileReceiver(agent: agent)
        let arrived = expectation(description: "arrived")
        receiver.onReport = { _ in arrived.fulfill() }
        receiver.receive(.init(id: Self.number, name: "film.mov", size: Int64(offered.body.count),
                               part: received.appendingPathComponent(".gone.solstream-part")))
        wait(for: [arrived], timeout: 10)
        XCTAssertEqual(offered.offsets, [0, 1000, 2000])
        XCTAssertEqual(try Data(contentsOf: received.appendingPathComponent("film.mov")), offered.body)
    }

    /// A host up to 2.9.0 may have given the number to another file since.
    func testAnOlderHostsFileStartsAgain() throws {
        let offered = Offered()
        let host = ScriptedHost { _, connection in
            Self.serve(connection) { $0["cmd"] as? String == "download" ? offered.answer($0) : #"{"ok":false}"# }
        }
        let port = try host.start(); defer { host.stop() }
        let agent = connected(to: port); defer { agent.disconnect() }
        let receiver = FileReceiver(agent: agent)
        let arrived = expectation(description: "arrived")
        receiver.onReport = { _ in arrived.fulfill() }
        let part = received.appendingPathComponent(".old.solstream-part")
        try Data(count: 1000).write(to: part)
        receiver.receive(.init(id: 1, name: "disk.img", size: Int64(offered.body.count), part: part))
        wait(for: [arrived], timeout: 10)
        XCTAssertEqual(offered.offsets, [0, 1000, 2000])
        XCTAssertEqual(try Data(contentsOf: received.appendingPathComponent("disk.img")), offered.body)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: received.path), ["disk.img"])
    }

    /// Quitting leaves nothing half come in Downloads.
    func testQuittingRemovesTheParts() throws {
        let receiver = FileReceiver(agent: AgentConnection(host: "192.0.2.5"))
        let part = received.appendingPathComponent(".a.solstream-part")
        try Data(count: 5).write(to: part)
        receiver.receive(.init(id: Self.number, name: "a.txt", size: 10, part: part))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(FileManager.default.fileExists(atPath: part.path))
        receiver.removeParts()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: received.path), [])
    }

    /// Queued from the PC at one address, and fetched at its other; at another
    /// PC's they are given up, with what had come of them.
    func testQueuedFilesGoWithThePCToItsOtherAddress() throws {
        let token = "00112233445566778899aabbccddeeff"
        for address in ["192.0.2.5", "100.64.0.5"] {
            TokenStore.set(token, for: address)
            TokenStore.setName("TEST-PC", for: address)
        }
        TokenStore.set("ffeeddccbbaa99887766554433221100", for: "192.0.2.9")
        TokenStore.setName("OTHER", for: "192.0.2.9")
        func queued(_ part: URL) throws -> FileReceiver {
            // Never connected: the first is lost at once and waits.
            let receiver = FileReceiver(agent: AgentConnection(host: "192.0.2.5"))
            try Data(count: 5).write(to: part)
            receiver.receive(.init(id: Self.number, name: "a.txt", size: 10, part: part))
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            XCTAssertTrue(receiver.hasFilesToCome)
            return receiver
        }
        let part = received.appendingPathComponent(".a.solstream-part")

        let first = try queued(part)
        var reports: [String] = []
        first.onReport = { reports.append($0) }
        let elsewhere = FileReceiver(agent: AgentConnection(host: "100.64.0.5"))
        first.replaced(by: elsewhere)
        XCTAssertEqual(reports, [])
        XCTAssertTrue(elsewhere.hasFilesToCome)
        XCTAssertTrue(FileManager.default.fileExists(atPath: part.path))

        let second = try queued(part)
        second.onReport = { reports.append($0) }
        second.replaced(by: FileReceiver(agent: AgentConnection(host: "192.0.2.9")))
        XCTAssertEqual(reports.count, 1)
        XCTAssertTrue(reports.first?.contains("another PC") == true, "\(reports)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: part.path), "the part was left behind")
    }

    /// Saved larger between the drop and its turn: the whole of it is sent. Its
    /// URL still gives the size read at the drop.
    func testAFileSavedBeforeItsTurnIsSentWhole() throws {
        let file = folder.appendingPathComponent("notes.txt")
        try Data(count: 1000).write(to: file)
        XCTAssertEqual(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, 1000)
        let saved = Data(repeating: 7, count: 5000)
        try saved.write(to: URL(fileURLWithPath: file.path))
        let lock = NSLock()
        var come = Data()
        let host = ScriptedHost { _, connection in
            Self.serve(connection) { request in
                guard let data = Data(base64Encoded: request["data"] as? String ?? ""),
                      let total = request["total"] as? Int else { return #"{"ok":false}"# }
                let count = lock.withLock { come += data; return come.count }
                return #"{"ok":true,"done":\#(count == total),"path":"C:\\notes.txt"}"#
            }
        }
        let port = try host.start(); defer { host.stop() }
        let agent = connected(to: port); defer { agent.disconnect() }
        let sent = expectation(description: "sent")
        agent.upload(file, as: "notes.txt") { _ in sent.fulfill() }
        wait(for: [sent], timeout: 10)
        XCTAssertEqual(lock.withLock { come }, saved)
    }

    /// A log still being written: sent as it was when dropped. The PC turns
    /// down a byte more than it was told of.
    func testAFileThatGrowsIsSentAsItWasDropped() throws {
        let file = folder.appendingPathComponent("app.log")
        let size = AgentConnection.transferChunkBytes + 1000
        try Data(count: size).write(to: file)
        let host = ScriptedHost { _, connection in
            var come = 0
            Self.serve(connection) { request in
                guard request["cmd"] as? String == "upload",
                      let data = Data(base64Encoded: request["data"] as? String ?? "") else {
                    return #"{"ok":false}"#
                }
                if come == 0, let handle = try? FileHandle(forWritingTo: file) {
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: Data(count: 500))
                    try? handle.close()
                }
                come += data.count
                guard request["total"] as? Int == size, come <= size else { return #"{"ok":false}"# }
                return #"{"ok":true,"done":\#(come == size),"path":"C:\\app.log"}"#
            }
        }
        let port = try host.start(); defer { host.stop() }
        let agent = connected(to: port); defer { agent.disconnect() }
        let sent = expectation(description: "sent")
        var path: String?
        agent.upload(file, as: "app.log") { path = $0; sent.fulfill() }
        wait(for: [sent], timeout: 20)
        XCTAssertEqual(path, "C:\\app.log")
        XCTAssertGreaterThan(try Data(contentsOf: file).count, size, "it did not grow")
    }
}
