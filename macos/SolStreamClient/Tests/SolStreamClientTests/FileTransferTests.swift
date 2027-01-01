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

    /// A disk that keeps the write waiting -- one asleep, or a server's --
    /// keeps nothing else waiting: the PC is still asked, and still answers.
    /// Held up too, the pings stopped, and the PC took this Mac for gone.
    func testADiskThatWaitsHoldsUpNothingElse() throws {
        // More than a pipe holds, so writing it waits for a reader.
        let body = Data(repeating: 7, count: 300_000)
        let host = ScriptedHost { _, connection in
            Self.serve(connection) { request in
                switch request["cmd"] as? String {
                case "download":
                    return #"{"type":"download","ok":true,"total":\#(body.count),"offset":0,"#
                        + #""data":"\#(body.base64EncodedString())"}"#
                case "windows": return #"{"type":"windows","windows":[]}"#
                default: return #"{"ok":false}"#
                }
            }
        }
        let port = try host.start(); defer { host.stop() }
        let agent = connected(to: port); defer { agent.disconnect() }
        let disk = Pipe()
        let ended = expectation(description: "ended")
        var outcome: AgentConnection.DownloadOutcome?
        agent.download(id: Self.number, size: Int64(body.count), into: disk.fileHandleForWriting) {
            outcome = $0
            ended.fulfill()
        }
        // The write is under way once some of it has come out.
        var come = try XCTUnwrap(disk.fileHandleForReading.read(upToCount: 1))
        let answered = expectation(description: "answered")
        agent.windows { _ in answered.fulfill() }
        let inTime = XCTWaiter.wait(for: [answered], timeout: 5) == .completed
        XCTAssertNil(outcome, "said to be written before it was")
        while come.count < body.count,
              let more = try disk.fileHandleForReading.read(upToCount: min(65_536, body.count - come.count)) {
            come += more
        }
        wait(for: [ended], timeout: 10)
        XCTAssertTrue(inTime, "the PC was not asked while the disk waited")
        XCTAssertEqual(outcome, .done)
        XCTAssertEqual(come, body)
    }

    /// Downloads that waits -- for its disk, or for the person to say whether
    /// SolStream may use it -- holds up the file and not SolStream, first as
    /// it is opened and then as it is saved; and the file comes whole.
    func testDownloadsThatWaitsHoldsUpOnlyTheFile() throws {
        let offered = Offered()
        let host = ScriptedHost { _, connection in
            Self.serve(connection) { $0["cmd"] as? String == "download" ? offered.answer($0) : #"{"ok":false}"# }
        }
        let port = try host.start(); defer { host.stop() }
        let agent = connected(to: port); defer { agent.disconnect() }
        let receiver = FileReceiver(agent: agent)
        var report: String?
        receiver.onReport = { report = $0 }
        func files() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: received.path)
        }

        FileReceiver.disk.suspend()
        var waits = true
        defer { if waits { FileReceiver.disk.resume() } }
        receiver.receive(.init(id: Self.number, name: "film.mov", size: Int64(offered.body.count)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(try files(), [], "it did not wait for the disk")
        XCTAssertEqual(offered.offsets, [])
        XCTAssertTrue(receiver.hasFilesToCome)

        // Let go for the opening alone: the saving waits in its turn.
        let saves = DispatchSemaphore(value: 0)
        defer { saves.signal() }
        FileReceiver.disk.async { saves.wait() }
        FileReceiver.disk.resume()
        waits = false
        waitUntil("every part has come") { offered.offsets == [0, 1000, 2000] }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertNil(report, "said to be saved before it was")
        XCTAssertFalse(try files().contains("film.mov"))
        saves.signal()
        waitUntil("it is saved") { report != nil }
        XCTAssertEqual(report?.hasPrefix("film.mov arrived"), true, report ?? "")
        XCTAssertEqual(try Data(contentsOf: received.appendingPathComponent("film.mov")), offered.body)
        XCTAssertEqual(try files(), ["film.mov"])
        XCTAssertFalse(receiver.hasFilesToCome)
        XCTAssertNotNil(try received.appendingPathComponent("film.mov")
            .resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties)
    }

    /// Quitting, or going to a PC, while Downloads still keeps a file from
    /// being opened: nothing is left there, and nothing is asked of the PC
    /// that was left. The same PC's next connection fetches both, in order.
    func testAFileStillBeingOpenedGoesWithTheOthers() throws {
        let lock = NSLock()
        var asked: [UInt64] = []
        let host = ScriptedHost { _, connection in
            connection.greetWithoutAuth()
            while let request = ScriptedHost.json(connection.readLine(timeout: 30)) {
                guard request["cmd"] as? String == "download",
                      let id = (request["id"] as? NSNumber)?.uint64Value else {
                    connection.send(#"{"type":"pong"}"#)
                    continue
                }
                if request["cancel"] == nil { lock.withLock { asked.append(id) } }
                connection.send(#"{"type":"download","ok":true,"total":1,"offset":0,"data":"QQ=="}"#)
            }
        }
        let port = try host.start(); defer { host.stop() }
        let agent = connected(to: port); defer { agent.disconnect() }
        func files() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: received.path).sorted()
        }
        /// Two files offered to `receiver`, and what `meanwhile` does before
        /// the disk lets the first be opened.
        func opened(by receiver: FileReceiver, _ meanwhile: () -> Void) {
            FileReceiver.disk.suspend()
            receiver.receive(.init(id: Self.number, name: "a.txt", size: 1))
            receiver.receive(.init(id: Self.number + 1, name: "b.txt", size: 1))
            meanwhile()
            FileReceiver.disk.resume()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        }
        var reports: [String] = [], progress: [String] = []
        func receiver(over agent: AgentConnection) -> FileReceiver {
            let receiver = FileReceiver(agent: agent)
            receiver.onReport = { reports.append($0) }
            receiver.onProgress = { progress.append($0) }
            return receiver
        }

        let quitting = receiver(over: agent)
        opened(by: quitting) { quitting.removeParts() }
        XCTAssertEqual(try files(), [])
        XCTAssertEqual(reports + progress, [])
        XCTAssertFalse(quitting.hasFilesToCome)
        XCTAssertFalse(TransferHold.shared.isHeld, "the Mac is kept awake for it")

        let left = receiver(over: agent)
        opened(by: left) {
            left.replaced(by: FileReceiver(agent: AgentConnection(host: "192.0.2.9")))
        }
        XCTAssertEqual(try files(), [])
        XCTAssertEqual(reports.count, 1)
        XCTAssertTrue(reports.first?.hasPrefix("2 files didn't arrive: SolStream connected to another PC") == true,
                      "\(reports)")
        XCTAssertEqual(progress, [])
        XCTAssertEqual(lock.withLock { asked }, [])

        reports = []
        let before = FileReceiver(agent: AgentConnection(host: "::1", port: port))
        before.onProgress = { _ in XCTFail("said by the one before") }
        let after = receiver(over: agent)
        opened(by: before) { before.replaced(by: after) }
        waitUntil("both are saved") { reports.count == 2 }
        XCTAssertEqual(try files(), ["a.txt", "b.txt"])
        XCTAssertEqual(lock.withLock { asked }, [Self.number, Self.number + 1])
    }

    /// Stopped from the menu, a file on its way and the one after it are gone
    /// at once, however long the PC takes over its next answer. The PC is told
    /// to let go of both, nothing is left in Downloads, and a file sent later
    /// comes as ever.
    func testFilesFromThePCCanBeStopped() throws {
        let offered = Offered(), lock = NSLock(), slow = DispatchSemaphore(value: 0)
        var letGo: [UInt64] = []
        let host = ScriptedHost { _, connection in
            Self.serve(connection) { request in
                guard request["cmd"] as? String == "download" else { return #"{"ok":false}"# }
                let id = (request["id"] as? NSNumber)?.uint64Value ?? 0
                if request["cancel"] != nil { lock.withLock { letGo.append(id) } }
                let answer = offered.answer(request)
                if id == Self.number, request["offset"] as? Int == 1000 { slow.wait() }
                return answer
            }
        }
        let port = try host.start(); defer { host.stop() }
        defer { slow.signal() }
        let agent = connected(to: port); defer { agent.disconnect() }
        let app = AppDelegate()
        let receiver = FileReceiver(agent: agent)
        app.fileReceiver = receiver
        let item = NSMenuItem(title: "", action: #selector(AppDelegate.stopSendingFiles),
                              keyEquivalent: "")
        XCTAssertFalse(app.validateMenuItem(item), "nothing to stop yet")
        var reports: [String] = [], progress: [String] = []
        receiver.onReport = { reports.append($0) }
        receiver.onProgress = { progress.append($0) }
        func files() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: received.path)
        }
        let size = Int64(offered.body.count)
        receiver.receive(.init(id: Self.number, name: "film.mov", size: size))
        receiver.receive(.init(id: Self.number + 1, name: "b.mov", size: size))
        waitUntil("the second part is asked for") { offered.offsets == [0, 1000] && progress.count > 1 }
        XCTAssertEqual(try files().count, 1)
        XCTAssertTrue(app.validateMenuItem(item))
        XCTAssertEqual(item.title, "Stop Receiving Files")

        app.stopSendingFiles()
        XCTAssertEqual(reports, [FileReceiver.stoppedText(["film.mov", "b.mov"])],
                       "it waited for the PC")
        XCTAssertFalse(receiver.hasFilesToCome)
        XCTAssertFalse(app.validateMenuItem(item))
        XCTAssertFalse(TransferHold.shared.isHeld, "the Mac is kept awake for it")
        FileReceiver.disk.sync {}
        XCTAssertEqual(try files(), [])
        app.stopSendingFiles()
        XCTAssertEqual(reports.count, 1, "said again with nothing left to stop")

        // One by the same name, while the PC still has the last answer to give.
        let said = progress.count
        receiver.receive(.init(id: Self.number + 2, name: "film.mov", size: size))
        slow.signal()
        waitUntil("the later one is saved") { reports.count == 2 }
        XCTAssertTrue(reports.last?.hasPrefix("film.mov arrived") == true, "\(reports)")
        XCTAssertEqual(try files(), ["film.mov"])
        XCTAssertEqual(try Data(contentsOf: received.appendingPathComponent("film.mov")), offered.body)
        XCTAssertEqual(offered.offsets, [0, 1000, 0, 1000, 2000], "more was asked of the one stopped")
        XCTAssertEqual(lock.withLock { letGo.sorted() }, [Self.number, Self.number + 1])
        XCTAssertEqual(progress.dropFirst(said).map { $0.contains(" 0%") }, [true, false, false, false])
    }

    /// Nor does a file have to be crossing to be stopped: one Downloads keeps
    /// waiting, one waiting for the connection, and one the receiver before
    /// is still fetching go too. One that has all come is saved.
    func testAFileIsStoppedWhereverItIs() throws {
        let offered = Offered(), slow = DispatchSemaphore(value: 0)
        let host = ScriptedHost { _, connection in
            Self.serve(connection) { request in
                guard request["cmd"] as? String == "download" else { return #"{"ok":false}"# }
                let answer = offered.answer(request)
                if request["offset"] as? Int == 1000 { slow.wait(); slow.signal() }
                return answer
            }
        }
        let port = try host.start(); defer { host.stop() }
        defer { slow.signal() }
        let agent = connected(to: port); defer { agent.disconnect() }
        var reports: [String] = []
        func receiver(over agent: AgentConnection) -> FileReceiver {
            let receiver = FileReceiver(agent: agent)
            receiver.onReport = { reports.append($0) }
            return receiver
        }
        func files() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: received.path)
        }
        let film = FileReceiver.Offer(id: Self.number, name: "film.mov",
                                      size: Int64(offered.body.count))
        let stopped = [FileReceiver.stoppedText(["film.mov"])]

        let opening = receiver(over: agent)
        Self.whileTheDiskWaits {
            opening.receive(film)
            XCTAssertTrue(opening.canStop)
            opening.stop()
            XCTAssertFalse(opening.canStop)
        }
        FileReceiver.disk.sync {}
        XCTAssertEqual(reports, stopped)
        XCTAssertEqual(try files(), [])
        XCTAssertEqual(offered.offsets, [])

        reports = []
        let away = receiver(over: AgentConnection(host: "192.0.2.5"))
        let part = received.appendingPathComponent(".a.solstream-part")
        try Data(count: 1000).write(to: part)
        var waits = false
        away.onProgress = { waits = waits || $0 == FileReceiver.waitingText(name: "film.mov") }
        away.receive(.init(id: Self.number, name: "film.mov", size: film.size, part: part))
        waitUntil("it waits for the connection") { waits }
        away.stop()
        FileReceiver.disk.sync {}
        XCTAssertEqual(reports, stopped)
        XCTAssertFalse(away.canStop)
        XCTAssertEqual(try files(), [])
        // Nor does the wait go on without them: it held up the next file, and
        // could give up on it with the patience these had used.
        away.receive(film)
        XCTAssertTrue(TransferHold.shared.isHeld, "the next file waits for nothing")
        // Quitting does not leave a stopped one's part to a disk that is busy.
        waitUntil("it waits too") { !TransferHold.shared.isHeld }
        XCTAssertEqual(try files().count, 1)
        try Self.whileTheDiskWaits {
            away.stop()
            XCTAssertEqual(try files().count, 1)
            away.removeParts()
            XCTAssertEqual(try files(), [])
        }

        reports = []
        let before = receiver(over: agent), after = receiver(over: agent)
        before.receive(film)
        waitUntil("it is on its way") { offered.offsets == [0, 1000] }
        // By way of one that is gone by now.
        autoreleasepool {
            let between = receiver(over: agent)
            before.replaced(by: between)
            between.replaced(by: after)
        }
        XCTAssertFalse(after.hasFilesToCome)
        XCTAssertTrue(after.canStop)
        after.stop()
        XCTAssertFalse(after.canStop)
        FileReceiver.disk.sync {}
        XCTAssertEqual(reports, stopped)
        XCTAssertEqual(try files(), [])
        slow.signal()

        reports = []
        let whole = receiver(over: agent)
        // The disk opens the file, and then keeps the saving waiting.
        let saves = DispatchSemaphore(value: 0)
        defer { saves.signal() }
        FileReceiver.disk.suspend()
        whole.receive(film)
        FileReceiver.disk.async { saves.wait() }
        FileReceiver.disk.resume()
        waitUntil("all of it has come") { !whole.canStop }
        XCTAssertTrue(whole.hasFilesToCome)
        whole.stop()
        XCTAssertEqual(reports, [])
        saves.signal()
        waitUntil("it is saved") { !reports.isEmpty }
        XCTAssertTrue(reports[0].hasPrefix("film.mov arrived"), reports[0])
        XCTAssertEqual(try files(), ["film.mov"])
    }

    /// `Downloads` does nothing until `body` is over, however it ends.
    private static func whileTheDiskWaits(_ body: () throws -> Void) rethrows {
        FileReceiver.disk.suspend()
        defer { FileReceiver.disk.resume() }
        try body()
    }

    /// A file still coming when its connection was replaced, and that one's in
    /// turn before the file was lost: it goes on over the newest, not to the
    /// one between, which fetches nothing and lost it without a word.
    func testAFileGoesOnOverTheNewestConnection() throws {
        let offered = Offered(), drop = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var dropped = false
        let host = ScriptedHost { _, connection in
            Self.serve(connection) { request in
                guard request["cmd"] as? String == "download" else { return #"{"ok":false}"# }
                if request["offset"] as? Int == 1000,
                   !lock.withLock({ defer { dropped = true }; return dropped }) {
                    drop.wait()
                    return nil
                }
                return offered.answer(request)
            }
        }
        let port = try host.start(); defer { host.stop() }
        defer { drop.signal() }
        let agent = connected(to: port), newest = connected(to: port)
        defer { agent.disconnect(); newest.disconnect() }
        var reports: [String] = []
        func receiver(over agent: AgentConnection) -> FileReceiver {
            let receiver = FileReceiver(agent: agent)
            receiver.onReport = { reports.append($0) }
            return receiver
        }
        let first = receiver(over: agent), last = receiver(over: newest)
        let between = receiver(over: AgentConnection(host: "::1", port: port))
        first.receive(.init(id: Self.number, name: "film.mov", size: Int64(offered.body.count)))
        waitUntil("it waits for its second part") { lock.withLock { dropped } }
        first.replaced(by: between)
        between.replaced(by: last)
        drop.signal()
        waitUntil("it has come") { !reports.isEmpty }
        XCTAssertEqual(reports.first?.hasPrefix("film.mov arrived"), true, "\(reports)")
        XCTAssertEqual(offered.offsets, [0, 1000, 2000])
        XCTAssertEqual(try Data(contentsOf: received.appendingPathComponent("film.mov")), offered.body)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: received.path), ["film.mov"])
        withExtendedLifetime(between) {}
    }

    /// The same through the app: left for one connection, and that for the
    /// next, before the file is known to be lost. The one between has nothing
    /// of its own to come, and is replaced all the same.
    func testTheAppTakesAFileOnToTheNewestConnection() throws {
        let offered = Offered(), drop = DispatchSemaphore(value: 0), lock = NSLock()
        var held = false
        let host = ScriptedHost { _, connection in
            Self.serve(connection) { request in
                guard request["cmd"] as? String == "download" else { return #"{"ok":false}"# }
                if request["offset"] as? Int == 1000,
                   !lock.withLock({ defer { held = true }; return held }) {
                    drop.wait()
                    return nil
                }
                return offered.answer(request)
            }
        }
        let port = try host.start(); defer { host.stop() }
        defer { drop.signal() }
        let first = connected(to: port), between = connected(to: port), newest = connected(to: port)
        defer { newest.disconnect() }
        _ = NSApplication.shared
        let app = AppDelegate()
        app.receiveFile(.init(id: Self.number, name: "film.mov", size: Int64(offered.body.count)),
                        from: first)
        waitUntil("it waits for its second part") { lock.withLock { held } }
        // All before the main queue hears that the file was lost.
        func leave(_ agent: AgentConnection) {
            agent.disconnect()
            for _ in 0..<5000 where agent.willReconnect { usleep(1000) }
            XCTAssertFalse(agent.willReconnect)
        }
        leave(first)
        app.takeOverFiles(with: between)
        leave(between)
        app.takeOverFiles(with: newest)
        XCTAssertTrue(app.fileReceiver?.agent === newest)
        let film = received.appendingPathComponent("film.mov")
        waitUntil("it has come") { FileManager.default.fileExists(atPath: film.path) }
        XCTAssertEqual(offered.offsets, [0, 1000, 2000])
        XCTAssertEqual(try? Data(contentsOf: film), offered.body)
    }

    /// Quitting just after going to another PC, with Downloads busy: the part
    /// file made for the PC that was left does not stay.
    func testQuittingAfterAReplacementLeavesNoPart() throws {
        func files() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: received.path)
        }
        let left = FileReceiver(agent: AgentConnection(host: "192.0.2.5"))
        let now = FileReceiver(agent: AgentConnection(host: "192.0.2.9"))
        left.receive(.init(id: Self.number, name: "a.txt", size: 1))
        FileReceiver.disk.sync {}
        XCTAssertEqual(try files().count, 1)
        try Self.whileTheDiskWaits {
            left.replaced(by: now)
            now.removeParts()
            XCTAssertEqual(try files(), [])
        }
    }

    /// The menu shows the files that came since it last did, the same again
    /// with nothing new, and their folder once they have been moved away.
    func testReceivedFilesAreShownInFinder() throws {
        let offered = Offered()
        let host = ScriptedHost { _, connection in
            Self.serve(connection) { $0["cmd"] as? String == "download" ? offered.answer($0) : #"{"ok":false}"# }
        }
        let port = try host.start(); defer { host.stop() }
        let agent = connected(to: port); defer { agent.disconnect() }
        _ = NSApplication.shared
        let app = AppDelegate()
        var shown: [[String]] = []
        app.showInFinder = { shown.append($0.map(\.lastPathComponent)) }
        let item = NSMenuItem(title: "", action: #selector(AppDelegate.revealReceivedFiles),
                              keyEquivalent: "")
        XCTAssertFalse(app.validateMenuItem(item), "nothing has come yet")
        var number = Self.number
        func come(_ names: String...) {
            for name in names {
                app.receiveFile(.init(id: number, name: name, size: Int64(offered.body.count)), from: agent)
                number += 1
            }
            waitUntil("they are saved") { app.fileReceiver?.hasFilesToCome == false }
        }
        func show() {
            let before = shown.count
            app.revealReceivedFiles()
            waitUntil("shown") { shown.count > before }
        }
        come("a.txt", "b.txt")
        XCTAssertTrue(app.validateMenuItem(item))
        show(); show()
        come("c.txt")
        show()
        try FileManager.default.removeItem(at: received.appendingPathComponent("c.txt"))
        show()
        XCTAssertEqual(shown, [["a.txt", "b.txt"], ["a.txt", "b.txt"], ["c.txt"], ["received"]])
        // Another by a name that is free again, once; and the folder gone.
        come("d.txt")
        try FileManager.default.removeItem(at: received.appendingPathComponent("d.txt"))
        come("d.txt")
        show()
        XCTAssertEqual(shown.last, ["d.txt"])
        try FileManager.default.removeItem(at: received)
        show()
        XCTAssertEqual(shown.last, [folder.lastPathComponent])
    }

    /// The progress names the key only while the key would stop that file: not
    /// once files are being sent, which it stops first, and again after. Said
    /// anew each time, as a file that waits has no next percent to say it with.
    func testTheProgressNamesTheKeyWhileItIsItsOwn() throws {
        let dropped = folder.appendingPathComponent("a.txt")
        try Data("one".utf8).write(to: dropped)
        let look = AppWindow.lookAtFile, disk = DispatchSemaphore(value: 0)
        let asked = expectation(description: "asked"), looked = expectation(description: "looked")
        AppWindow.lookAtFile = {
            asked.fulfill()
            _ = disk.wait(timeout: .now() + 20)
            defer { looked.fulfill() }
            return look($0)
        }
        defer { AppWindow.lookAtFile = look }
        _ = NSApplication.shared
        let app = AppDelegate()
        app.showsWindows = false
        app.agent = AgentConnection(host: "192.0.2.5")
        app.streamHost = "192.0.2.5"
        app.session = AppWindow.unshownSession()
        app.streamDisplay = RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 0, y: 0,
                                          width: 3600, height: 2338, isPrimary: true, isCaptured: true)
        let window = try XCTUnwrap(app.addAppWindow(
            target: RemoteWindow(id: 1, pid: 1, title: "A", className: "A", x: 0, y: 0, width: 800,
                                 height: 600, isOccluded: false, occludedBy: nil, captionInset: 0),
            tile: CGRect(x: 0, y: 0, width: 800, height: 600)))
        app.receiveFile(.init(id: Self.number, name: "film.mov", size: 3000),
                        from: try XCTUnwrap(app.agent))
        let waiting = FileReceiver.waitingText(name: "film.mov")
        let withKey = AppDelegate.receivingNote(waiting, stops: true)
        waitUntil("it waits for the connection") { window.shownNote == withKey }

        XCTAssertTrue(window.filesDropped([dropped]))
        XCTAssertEqual(window.shownNote, waiting, "the key would stop the files being sent")
        wait(for: [asked], timeout: 10)
        app.stopSendingFiles()
        XCTAssertEqual(window.shownNote, withKey)
        app.stopSendingFiles()
        XCTAssertEqual(window.shownNote, FileReceiver.stoppedText(["film.mov"]))
        waitUntil("the drop has ended") { !AppWindow.isSendingFiles }
        disk.signal()
        wait(for: [looked], timeout: 10)
        window.close()
    }

    /// The progress goes where the person does: to another window when its own
    /// closes, to the app list after the last, and back to the next window.
    /// Said at once each time, as one that waits has no next percent.
    func testTheProgressFollowsThePerson() throws {
        _ = NSApplication.shared
        // The second part is held back, and the PC's other answers with it.
        let offered = Offered(), held = DispatchSemaphore(value: 0)
        let host = ScriptedHost { _, connection in
            Self.serve(connection) { request in
                switch request["cmd"] as? String {
                case "download":
                    if request["offset"] as? Int == 1000 { held.wait() }
                    return offered.answer(request)
                case "windows": return ScriptedHost.windows
                case "apps": return #"{"type":"apps","apps":[]}"#
                default: return #"{"ok":false}"#
                }
            }
        }
        let port = try host.start(); defer { host.stop() }
        defer { held.signal() }
        let agent = connected(to: port); defer { agent.disconnect() }
        let app = AppDelegate()
        app.showsWindows = false
        app.showList = { _, _ in }
        func stream() {
            app.agent = agent
            app.streamHost = "::1"
            app.session = AppWindow.unshownSession()
            app.streamDisplay = RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 0, y: 0,
                                              width: 3600, height: 2338, isPrimary: true,
                                              isCaptured: true)
        }
        func window(_ id: UInt64) throws -> AppWindow {
            try XCTUnwrap(app.addAppWindow(
                target: RemoteWindow(id: id, pid: 1, title: "A", className: "A", x: 0, y: 0, width: 800,
                                     height: 600, isOccluded: false, occludedBy: nil, captionInset: 0),
                tile: CGRect(x: 0, y: 0, width: 800, height: 600)))
        }
        stream()
        let first = try window(1)
        app.receiveFile(.init(id: Self.number, name: "film.mov", size: Int64(offered.body.count)), from: agent)
        let note = AppDelegate.receivingNote(FileReceiver.receivingText(name: "film.mov", percent: 33,
                                                                         queued: 0), stops: true)
        waitUntil("a third has come") { first.shownNote == note }
        let next = try window(2), second = try window(4)
        XCTAssertNotEqual(next.shownNote, note, "said twice")
        first.close()
        waitUntil("the next says it") { next.shownNote == note }
        XCTAssertNotEqual(second.shownNote, note, "said twice")

        // Off the screen, and not yet off the app's list: what comes now is
        // for the other.
        next.close()
        XCTAssertEqual(app.appWindows.count, 2)
        app.fileReceiver?.onProgress?(FileReceiver.receivingText(name: "film.mov", percent: 33, queued: 0))
        XCTAssertEqual(second.shownNote, note)
        waitUntil("it is gone") { app.appWindows.count == 1 }
        XCTAssertEqual(second.shownNote, note)
        second.close()
        waitUntil("the list is back") { app.picker != nil }
        let list = try XCTUnwrap(app.picker)
        list.present(windows: [], apps: [])
        XCTAssertEqual(list.receiving, note)
        XCTAssertTrue(list.statusText.contains(note), list.statusText)

        stream()
        let third = try window(3)
        XCTAssertEqual(third.shownNote, note)
        XCTAssertNil(list.receiving)
        XCTAssertFalse(list.statusText.contains(note))

        app.leaveHost()
        XCTAssertNil(app.picker)
    }

    /// The window it was in closes: on in the one in front of the rest, not
    /// the one opened first, and never in a dialog that goes along with it.
    func testTheProgressGoesToTheWindowBehind() throws {
        _ = NSApplication.shared
        // While it closes, told that its files to the PC were stopped; or not
        // told a thing until it is off the list.
        for whileClosing in [true, false] {
            // Nothing of the file comes.
            let held = DispatchSemaphore(value: 0)
            let host = ScriptedHost { _, connection in
                Self.serve(connection) { request in
                    if request["cmd"] as? String == "download" { held.wait() }
                    return #"{"ok":false}"#
                }
            }
            let port = try host.start(); defer { host.stop() }
            defer { held.signal() }
            let agent = connected(to: port); defer { agent.disconnect() }
            let app = AppDelegate()
            app.showsWindows = false
            app.showList = { _, _ in }
            app.agent = agent
            app.streamHost = "::1"
            app.session = AppWindow.unshownSession()
            app.streamDisplay = RemoteDisplay(name: "D", adapter: "Virtual Display Driver", x: 0, y: 0,
                                              width: 3600, height: 2338, isPrimary: true,
                                              isCaptured: true)
            let all = try (1...5).map { id in
                try XCTUnwrap(app.addAppWindow(
                    target: RemoteWindow(id: id, pid: 1, title: "A", className: "A", x: 0, y: 0, width: 800,
                                         height: 600, isOccluded: false, occludedBy: nil, captionInset: 0),
                    tile: CGRect(x: 0, y: 0, width: 800, height: 600)))
            }
            let back = all[0], dialogOfDialog = all[1], dialog = all[2], behind = all[3], front = all[4]
            dialog.ownerID = front.remoteWindowID
            dialogOfDialog.ownerID = dialog.remoteWindowID
            let order = [front, dialogOfDialog, dialog, behind, back].compactMap(\.window)
            app.windowsInOrder = { order }
            app.receiveFile(.init(id: Self.number, name: "film.mov", size: 10), from: agent)
            let note = AppDelegate.receivingNote(
                FileReceiver.receivingText(name: "film.mov", percent: 0, queued: 0), stops: true)
            waitUntil("the one in front says it") { front.shownNote == note }

            front.close()
            if whileClosing {
                front.onSendingChange?()
                XCTAssertEqual(app.appWindows.count, 5)
                XCTAssertEqual(behind.shownNote, note)
            }
            waitUntil("it and its dialogs are gone") { app.appWindows.count == 2 }
            XCTAssertEqual(behind.shownNote, note)
            XCTAssertNotEqual(back.shownNote, note, "in the one opened first")
            for window in [dialog, dialogOfDialog] {
                XCTAssertNotEqual(window.shownNote, note, "in a dialog that goes too")
            }
            app.leaveHost()
        }
    }

    /// Quitting sees to a part file there is, and not to one still to be made:
    /// asking for that one would wait for the disk, or macOS's question.
    func testAnOpeningCalledOffHasOnlyTheFileItMade() throws {
        let part = received.appendingPathComponent(".a.solstream-part")
        let early = FileReceiver.Opening(.init(id: Self.number, name: "a.txt", size: 1))
        XCTAssertNil(early.callOff())
        XCTAssertFalse(early.create(part))
        XCTAssertFalse(FileManager.default.fileExists(atPath: part.path))
        let late = FileReceiver.Opening(.init(id: Self.number, name: "a.txt", size: 1))
        XCTAssertTrue(late.create(part))
        XCTAssertEqual(late.callOff(), part)
    }

    /// Called off before its turn came, a file has nothing made for it in
    /// Downloads, not even the folder.
    func testAFileCalledOffInTimeLeavesDownloadsAlone() {
        let folder = received.appendingPathComponent("SolStream", isDirectory: true)
        FileReceiver.folderOverride = folder
        let receiver = FileReceiver(agent: AgentConnection(host: "192.0.2.5"))
        FileReceiver.disk.suspend()
        receiver.receive(.init(id: Self.number, name: "a.txt", size: 1))
        receiver.removeParts()
        FileReceiver.disk.resume()
        FileReceiver.disk.sync {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    /// Made and then not to be written to: the empty file goes at once, also
    /// when the offer is handed on before the main queue hears of it.
    func testAPartFileThatCannotBeOpenedIsNotLeft() throws {
        // Nobody may write to a file once it is made in there, its owner
        // included.
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["+a", "everyone deny write,append,file_inherit,only_inherit", received.path]
        try chmod.run()
        chmod.waitUntilExit()
        XCTAssertEqual(chmod.terminationStatus, 0)
        for handedOn in [false, true] {
            let receiver = FileReceiver(agent: AgentConnection(host: "192.0.2.5"))
            var reports: [String] = []
            receiver.onReport = { reports.append($0) }
            receiver.receive(.init(id: Self.number, name: "a.txt", size: 1))
            FileReceiver.disk.sync {}
            if handedOn {
                receiver.replaced(by: FileReceiver(agent: AgentConnection(host: "192.0.2.9")))
            }
            waitUntil("it is said") { reports.count == 1 }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            FileReceiver.disk.sync {}
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: received.path), [])
            XCTAssertEqual(reports.count, 1)
            XCTAssertEqual(reports.first?.hasPrefix(handedOn ? "a.txt didn't arrive" : "Couldn't save a.txt"),
                           true, "\(reports)")
        }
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
        FileReceiver.disk.sync {}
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

    private func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                           _ holds: () -> Bool) {
        let end = Date().addingTimeInterval(20)
        while !holds(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        XCTAssertTrue(holds(), what, file: file, line: line)
    }
}
