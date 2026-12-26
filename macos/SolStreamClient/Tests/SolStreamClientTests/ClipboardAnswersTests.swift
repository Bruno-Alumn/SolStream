import AppKit
import XCTest
@testable import AgentChannel
@testable import SolStreamClient

/// Answers lost, clipboards emptied and things that do not cross, on a host
/// from before it said whose its copy is, and on one that says so.
final class ClipboardAnswersTests: XCTestCase {
    /// Unless it `marks`, as every host up to 2.9.0.
    final class PC {
        var seq = 100, text = "", png: Data?, down = false, refuses = false, loses = false, marks = false, ours = false, files = false
        var writes: [String] = [], pulls = 0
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
                if loses { down = true; loses = false; return done(nil) }
                done(s)
            }, readImage: { [unowned self] _, done in pulls += 1; done(png.map { $0 + Data([0]) }) },
               writeImage: { [unowned self] d, done in
                writes.append("picture")
                if down { return done(nil) }
                text = ""; png = d; ours = true; seq += 2
                let s = seq; seq += 1
                if loses { down = true; loses = false; return done(nil) }
                done(s)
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
    func macPicture() {
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        board.clearContents()
        board.setData(image.representation(using: .png, properties: [:])!, forType: .png)
        board.setString("beside it", forType: .init("com.example.layers"))
    }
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
}
