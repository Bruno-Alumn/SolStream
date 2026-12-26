import AppKit
import XCTest
@testable import AgentChannel
@testable import MediaSession
@testable import SolStreamClient

/// Answers lost, clipboards emptied and things that do not cross, on a host
/// from before it said whose its copy is, and on one that says so.
final class ClipboardAnswersTests: XCTestCase {
    /// Unless it `marks`, as every host up to 2.9.0.
    final class PC {
        var seq = 100, text = "", png: Data?, down = false, refuses = false, loses = false, marks = false, ours = false, files = false
        var writes: [String] = [], pulls = 0, marksAsked = 0, busy = 0
        func copy(_ t: String, files: Bool = false) { self.files = files; text = t; png = nil; ours = false; seq += 3 }
        func copyPicture(_ d: Data) { text = ""; png = d; ours = false; seq += 3 }
        var host: ClipboardBridge.Host {
            .init(read: { [unowned self] since, done in
                if down { return done(nil) }
                let same = since == seq
                done(.init(text: same ? "" : text, sequence: seq, isUnchanged: same, wasTruncated: false,
                           isPrivate: false, hasImage: !same && png != nil, isOurs: marks && !same ? ours : nil,
                           isEmpty: marks && !same ? text.isEmpty && png == nil && !files : nil))
            }, write: { [unowned self] t, done in
                writes.append(t)
                if down || refuses { return done(nil) }
                text = t; png = nil; files = false; ours = true; seq += 2
                let s = seq; seq += 1
                if loses { down = true; loses = false; return done(AgentConnection.answerLost) }
                done(s)
            }, readImage: { [unowned self] _, done in pulls += 1; done(png.map { $0 + Data([0]) }) },
               writeImage: { [unowned self] d, done in
                writes.append("picture")
                if down || refuses { return done(nil) }
                text = ""; png = d; ours = true; seq += 2
                let s = seq; seq += 1
                if loses { down = true; loses = false; return done(AgentConnection.answerLost) }
                done(s)
            }, imageMark: { [unowned self] s, done in
                marksAsked += 1
                if down || busy > 0 || s != seq { busy -= 1; return done(nil) }
                done(png.map { AgentConnection.pictureMark(start: $0 + Data([0]), total: $0.count + 1) })
            }, name: "a-pc")
        }
    }
    var board: NSPasteboard!, bridge: ClipboardBridge!, pc: PC!
    override func setUp() {
        board = NSPasteboard(name: .init("SolStream.tests.\(UUID().uuidString)")); pc = PC()
    }
    override func tearDown() { bridge?.stop(); bridge = nil; board.releaseGlobally() }
    func drain() { let e = expectation(description: "d"); DispatchQueue.main.async { e.fulfill() }; wait(for: [e], timeout: 2) }
    func sync(_ n: Int = 1) { for _ in 0..<n { bridge.syncNow(); drain(); drain(); drain() } }
    func open() {
        bridge?.stop()
        bridge = ClipboardBridge(host: pc.host, pasteboard: board, settleTime: 0, polls: false) { true }
        bridge.start(resuming: false); sync(2)
    }
    func mac(_ t: String, pw: Bool = false) {
        board.clearContents(); board.setString(t, forType: .string)
        if pw { board.setString("", forType: .init("org.nspasteboard.ConcealedType")) }
    }
    func macPicture(wide: Int = 2) {
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: wide, pixelsHigh: 2, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        board.clearContents()
        board.setData(image.representation(using: .png, properties: [:])!, forType: .png)
        board.setString("beside it", forType: .init("com.example.layers"))
    }
    let q = Data([1, 2, 3])
    var macText: String? { board.string(forType: .string) }

    /// A taken, its answer lost with the connection; B copied while down.
    func testACopyTakenWithItsAnswerLostIsNotNewer() {
        pc.copy("old"); open()
        pc.loses = true; mac("A"); sync(3)
        XCTAssertEqual(pc.text, "A", "precondition")
        mac("B"); sync(3)
        pc.down = false; bridge.hostCameBack(); sync(4)
        XCTAssertEqual(macText, "B"); XCTAssertEqual(pc.text, "B")
    }
    /// The same with a host that marks.
    func testACopyTakenWithItsAnswerLostIsNotNewerOnAHostThatMarks() {
        pc.marks = true; pc.copy("old"); open()
        pc.loses = true; mac("A"); sync(3); mac("B"); sync(3)
        pc.down = false; bridge.hostCameBack(); sync(4)
        XCTAssertEqual(macText, "B"); XCTAssertEqual(pc.text, "B")
    }
    func testAPictureTakenWithItsAnswerLostIsNotNewer() {
        pc.copy("old"); open()
        pc.loses = true; macPicture(); sync(3)
        XCTAssertNotNil(pc.png, "precondition")
        mac("B"); sync(3)
        pc.down = false; bridge.hostCameBack(); sync(4)
        XCTAssertEqual(macText, "B"); XCTAssertEqual(pc.text, "B")
    }
    func testAPictureTakenWithItsAnswerLostStaysAsItIsHere() {
        pc.copy("old"); open()
        pc.loses = true; macPicture()
        let before = board.changeCount
        sync(3)
        pc.down = false; bridge.hostCameBack(); sync(4)
        XCTAssertEqual(board.changeCount, before, "the Mac's picture was replaced by its own round trip")
        XCTAssertEqual(pc.pulls, 0)
    }
    /// Back before the second try: only one refusal.
    func testAPictureTakenWithItsAnswerLostStaysAsItIsHereAtTheSecondTry() {
        pc.copy("old"); open()
        pc.loses = true; macPicture()
        let before = board.changeCount
        sync(1); pc.down = false; sync(4)
        XCTAssertEqual(board.changeCount, before, "the Mac's picture was replaced by its own round trip")
        XCTAssertEqual(pc.pulls, 0)
    }
    func testTheMacsWordsDoNotComeBackOverAPassword() {
        pc.copy("old"); open()
        mac("A"); bridge.syncNow(); drain()
        XCTAssertEqual(pc.text, "A", "precondition")
        mac("pw", pw: true); sync(3)
        XCTAssertEqual(macText, "pw")
    }
    func testTheMacsPictureDoesNotComeBackOverAPassword() {
        pc.copy("old"); open()
        macPicture(); bridge.syncNow(); drain()
        XCTAssertNotNil(pc.png, "precondition")
        mac("pw", pw: true); sync(3)
        XCTAssertEqual(macText, "pw")
    }
    /// The PC's clipboard is emptied, with nothing copied there.
    func testAKeptCopyIsNotGivenUpForNothing() {
        pc.marks = true; pc.copy("old"); open()
        pc.down = true; mac("X"); sync(3)
        pc.down = false; pc.copy(""); sync(1)
        bridge.hostCameBack(); sync(3)
        XCTAssertEqual(pc.text, "X")
    }
    /// Refused twice with the clipboard readable, then emptied.
    func testARefusedCopyIsNotGivenUpForNothing() {
        pc.marks = true; pc.copy("old"); open()
        pc.refuses = true; mac("X"); sync(3)
        XCTAssertEqual(pc.writes.count, 2, "precondition")
        pc.refuses = false; pc.copy(""); sync(1)
        bridge.hostCameBack(); sync(3)
        XCTAssertEqual(pc.text, "X")
    }
    /// Files copied in Explorer: no text and no picture, under another number.
    func testARefusedCopyDoesNotGoOverFilesCopiedThere() {
        for marks in [false, true] {
            pc = PC(); pc.marks = marks
            pc.copy("old"); open()
            pc.refuses = true; mac("X \(marks)"); sync(1)
            XCTAssertEqual(pc.writes.count, 1, "precondition")
            pc.refuses = false; pc.copy("", files: true); sync(3)
            XCTAssertEqual(pc.writes.count, 1, "went over the files, marks: \(marks)")
        }
    }

    /// The PC's clipboard was busy because somebody was copying a picture there.
    func testARefusedPictureDoesNotGoOverANewerOne() {
        pc.copy("old"); open()
        pc.down = true; macPicture(); sync(1); pc.down = false
        pc.copyPicture(q); sync(5)
        XCTAssertEqual(pc.png, q, "the refused picture went over a newer one on the PC")
        XCTAssertEqual(pc.writes.count, 1)
    }

    /// Refused twice, and then a picture is copied on the PC.
    func testAPictureCopiedThereAfterARefusedOneComes() {
        pc.copy("old"); open()
        pc.down = true; macPicture(); sync(4); pc.down = false
        pc.copyPicture(q); sync(4)
        XCTAssertGreaterThan(pc.pulls, 0, "the PC's new picture never came")
    }

    /// The same with text copied here in between.
    func testAPictureCopiedThereAfterARefusedOneAndTextComes() {
        pc.copy("old"); open()
        pc.down = true; macPicture(); sync(3); mac("B"); sync(3)
        pc.copyPicture(q); pc.down = false; bridge.hostCameBack(); sync(4)
        XCTAssertEqual(pc.png, q); XCTAssertGreaterThan(pc.pulls, 0)
    }

    /// The same with a password.
    func testAPictureCopiedThereAfterARefusedOneAndAPasswordComes() {
        pc.copy("old"); open()
        pc.down = true; macPicture(); sync(3); mac("pw", pw: true); sync(2)
        pc.copyPicture(q); pc.down = false; bridge.hostCameBack(); sync(4)
        XCTAssertGreaterThan(pc.pulls, 0, "the PC's new picture never came")
    }

    /// A picture the PC had, brought over or its own opening's, whose number
    /// moves while a copy made here since is kept, refused or missed: it is no
    /// newer, whether what was refused is a picture or text.
    func testAPictureSeenBeforeIsNotNewerThanARefusedCopy() {
        for marks in [false, true] { for text in [false, true] { for unseen in [false, true] {
            let which = "marks \(marks), text \(text), unseen \(unseen)"
            pc = PC(); pc.marks = marks; pc.copyPicture(q)
            if unseen {
                open(); mac("first"); bridge.stop(); pc.refuses = true
                open()
            } else {
                open(); XCTAssertEqual(pc.pulls, 1, "precondition, \(which)")
                pc.refuses = true
            }
            if text { mac("X") } else { macPicture() }
            let copy = board.changeCount
            sync(5)
            pc.seq += 1; sync(4)
            XCTAssertEqual(board.changeCount, copy, "an older picture replaced the refused copy, \(which)")
            pc.seq += 1; pc.refuses = false; bridge.hostCameBack(); sync(4)
            XCTAssertEqual(board.changeCount, copy, which)
            XCTAssertTrue(pc.ours, "and it reaches the PC, \(which)")
        } } }
    }

    /// This Mac's own earlier picture, on a host that does not say whose it is.
    func testTheMacsEarlierPictureIsNotNewerThanARefusedOne() {
        pc.copy("old"); open(); macPicture(); sync(3)
        XCTAssertTrue(pc.ours, "precondition")
        pc.refuses = true; macPicture(wide: 3)
        let copy = board.changeCount
        sync(5); pc.seq += 1; sync(4)
        XCTAssertEqual(board.changeCount, copy, "its own older picture came back over the refused one")
        XCTAssertEqual(pc.pulls, 0)
    }

    /// Another picture copied over the one seen before is newer all the same.
    func testAnotherPictureOverOneSeenBeforeComes() {
        for marks in [false, true] {
            pc = PC(); pc.marks = marks; pc.copyPicture(q); open()
            pc.refuses = true; macPicture(); sync(5)
            let new = Data([4, 5, 6])
            pc.copyPicture(new); sync(4)
            XCTAssertEqual(board.data(forType: .png), new + Data([0]), "the PC's new picture never came")
            pc.refuses = false; bridge.hostCameBack(); sync(3)
            XCTAssertEqual(pc.png, new, "the refused picture went over a newer one")
        }
    }

    /// The picture is asked for its mark only while a copy is kept, and a PC
    /// whose clipboard stays held is not asked for ever.
    func testAPictureIsAskedForItsMarkOnlyWhileACopyIsKept() {
        pc.copyPicture(q); open(); mac("A"); sync(4); pc.copyPicture(q); sync(4)
        XCTAssertEqual(pc.marksAsked, 0)
        pc.marks = true; mac("first"); bridge.stop(); pc.refuses = true; pc.busy = 100
        open(); sync(12)
        XCTAssertEqual(pc.marksAsked, 3)
    }

    /// Copied here with no connection, and then one on the PC.
    func testAPictureCopiedDuringADropDoesNotGoOverANewerOne() {
        pc.copy("old"); open()
        pc.down = true; macPicture(); sync(4)
        pc.copyPicture(q); pc.down = false; bridge.hostCameBack(); sync(4)
        XCTAssertEqual(pc.png, q, "the refused picture went over a newer one")
    }

    /// Taken, with its answer lost, and then a password copied here.
    func testWordsTakenWithTheirAnswerLostDoNotComeBackOverAPassword() {
        pc.copy("old"); open()
        pc.loses = true; mac("A"); sync(1)
        XCTAssertEqual(pc.text, "A")
        mac("pw", pw: true); sync(2)
        pc.down = false; bridge.hostCameBack(); sync(4)
        XCTAssertEqual(macText, "pw")
    }

    /// The same with files copied here.
    func testWordsTakenWithTheirAnswerLostDoNotComeBackOverFiles() {
        pc.copy("old"); open()
        pc.loses = true; mac("A"); sync(1)
        board.clearContents(); board.writeObjects([URL(fileURLWithPath: "/etc/hosts") as NSURL])
        let n = board.changeCount; sync(2)
        pc.down = false; bridge.hostCameBack(); sync(4)
        XCTAssertEqual(board.changeCount, n, "files replaced by the Mac's own older words")
    }

    /// Files the PC has had all along, whose number moves as they are pasted there.
    func testACopyRefusedOverFilesSeenBeforeStillGoes() {
        for marks in [false, true] {
            pc = PC(); pc.marks = marks
            pc.copy("old"); open()
            pc.copy("", files: true); sync(2)
            pc.refuses = true; mac("X\(marks)"); sync(1)
            pc.refuses = false; pc.seq += 1; sync(5)
            bridge.hostCameBack(); sync(3)
            XCTAssertEqual(pc.text, "X\(marks)", "the newer Mac copy never went")
        }
    }

    /// Files there before it, and others copied after it.
    func testACopyTakenWithItsAnswerLostDoesNotGoOverFilesCopiedAfterIt() {
        for marks in [false, true] {
            pc = PC(); pc.marks = marks
            pc.copy("old"); open(); pc.copy("", files: true); sync(2)
            pc.loses = true; mac("A\(marks)"); sync(1)
            XCTAssertEqual(pc.text, "A\(marks)")
            pc.copy("", files: true); pc.down = false; bridge.hostCameBack(); sync(4)
            XCTAssertTrue(pc.files, "files copied after the Mac's copy were replaced, marks \(marks)")
        }
    }

    /// Told apart by the connection: a copy whose answer was lost, one the PC
    /// refused, and one there was nobody to send to.
    func testTheConnectionSaysWhetherACopyWasSent() throws {
        let store = try TemporaryPairings()
        defer { withExtendedLifetime(store) {} }
        let token = "00112233445566778899aabbccddeeff"
        let host = ScriptedHost { _, connection in
            guard let channel = connection.greetAndAuthenticate(token: token)?.channel else { return }
            while let record = connection.readRecord(timeout: 10), let plain = try? channel.openAsHost(record),
                  let request = ScriptedHost.json(String(decoding: plain, as: UTF8.self)) {
                let command = request["cmd"] as? String ?? ""
                if request["text"] as? String == "lost" || request["offset"] as? Int ?? 0 > 0 {
                    return connection.close()
                }
                connection.sendRecord(command == "clipboardImage"
                    ? #"{"type":"clipboardImage","ok":\#(request["total"] as? Int ?? 0 > 100)}"#
                    : #"{"type":"\#(command)","ok":false}"#, sealedBy: channel)
            }
        }
        let port = try host.start()
        defer { host.stop() }
        func connected(_ body: (AgentConnection) -> Void) {
            let agent = AgentConnection(host: "::1", port: port, token: token)
            defer { agent.disconnect() }
            agent.connect()
            let end = Date().addingTimeInterval(5)
            while !agent.isConnected, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertTrue(agent.isConnected)
            body(agent)
        }
        func answer(_ ask: (@escaping (Int?) -> Void) -> Void) -> Int? {
            let answered = expectation(description: "answered")
            var got: Int?
            ask { got = $0; answered.fulfill() }
            wait(for: [answered], timeout: 5)
            return got
        }
        connected { agent in
            XCTAssertNil(answer { agent.setClipboard("refused", completion: $0) })
            XCTAssertNil(answer { agent.setClipboardImage(Data(count: 50), completion: $0) })
            XCTAssertEqual(answer { agent.setClipboard("lost", completion: $0) }, AgentConnection.answerLost)
        }
        connected { agent in
            let chunk = AgentConnection.transferChunkBytes
            XCTAssertEqual(answer { agent.setClipboardImage(Data(count: chunk + 1), completion: $0) },
                           AgentConnection.answerLost)
        }
        connected { agent in
            let chunk = AgentConnection.transferChunkBytes
            XCTAssertNil(answer { agent.setClipboardImage(Data(count: 2 * chunk + 1), completion: $0) },
                         "its last part never went")
        }
        let nobody = AgentConnection(host: "::1", port: port, token: token)
        XCTAssertNil(answer { nobody.setClipboard("lost", completion: $0) })
        XCTAssertNil(answer { nobody.setClipboardImage(Data(count: 50), completion: $0) })
    }
}
