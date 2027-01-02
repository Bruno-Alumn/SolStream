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
        var asked: (() -> Void)?
        /// Its number moved last as the program that had copied was closed.
        var left = false
        /// The picture there cannot be given, as one too big.
        var unreadable = false
        func closeTheProgram() { seq += 1; left = marks }
        var writes: [String] = [], pulls = 0, marksAsked = 0, busy = 0
        func copy(_ t: String, files: Bool = false) { self.files = files; text = t; png = nil; ours = false; left = false; seq += 3 }
        func copyPicture(_ d: Data) { text = ""; png = d; ours = false; left = false; seq += 3 }
        var host: ClipboardBridge.Host {
            .init(read: { [unowned self] since, done in
                if down { return done(nil) }
                let same = since == seq
                done(.init(text: same ? "" : text, sequence: seq, isUnchanged: same, wasTruncated: false,
                           isPrivate: false, hasImage: !same && png != nil, isOurs: marks && !same ? ours : nil,
                           isEmpty: marks && !same ? text.isEmpty && png == nil && !files : nil,
                           isLeft: !same && left && since != nil))
            }, write: { [unowned self] t, done in
                writes.append(t)
                if down || refuses { return done(nil) }
                text = t; png = nil; files = false; ours = true; seq += 2
                let s = seq; seq += 1
                if loses { down = true; loses = false; return done(AgentConnection.answerLost) }
                done(s)
            }, readImage: { [unowned self] _, done in pulls += 1; done(unreadable ? nil : png.map { $0 + Data([0]) }) },
               writeImage: { [unowned self] d, done in
                writes.append("picture")
                if down || refuses { return done(nil) }
                text = ""; png = d; ours = true; seq += 2
                let s = seq; seq += 1
                if loses { down = true; loses = false; return done(AgentConnection.answerLost) }
                done(s)
            }, imageMark: { [unowned self] s, done in
                marksAsked += 1; asked?()
                if down || unreadable || busy > 0 || s != seq { busy -= 1; return done(nil) }
                done(png.map { AgentConnection.pictureMark(of: $0 + Data([0])) })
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
    func open(resuming: Bool = false, markPause: TimeInterval? = nil) {
        bridge?.stop()
        bridge = ClipboardBridge(host: pc.host, pasteboard: board, settleTime: 0, polls: false) { true }
        if let markPause { bridge.markPause = { _ in markPause } }
        bridge.start(resuming: resuming); sync(2)
    }
    func mac(_ t: String, pw: Bool = false) {
        board.clearContents(); board.setString(t, forType: .string)
        if pw { board.setString("", forType: .init("org.nspasteboard.ConcealedType")) }
    }
    private static func tinyPNG(wide: Int) -> Data {
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: wide, pixelsHigh: 2, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return image.representation(using: .png, properties: [:])!
    }
    func macPicture(wide: Int = 2) {
        board.clearContents()
        board.setData(Self.tinyPNG(wide: wide), forType: .png)
        board.setString("beside it", forType: .init("com.example.layers"))
    }
    let q = ClipboardAnswersTests.tinyPNG(wide: 1)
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

    /// Words, files or a picture copied on the PC, and then something here that
    /// does not cross. The program on the PC is closed, and with it the number
    /// of its clipboard moves.
    func testAClosedProgramOnThePCBringsNothingBack() {
        for picture in [false, true] { for resuming in [false, true] {
            let which = "picture \(picture), sync turned on \(resuming)"
            pc = PC(); pc.marks = true
            func copyThere() { if picture { pc.copyPicture(q) } else { pc.copy("words") } }
            copyThere()
            open(resuming: resuming)
            mac("secret", pw: true)
            sync(2)
            pc.closeTheProgram(); sync(4)
            XCTAssertEqual(macText, "secret", which)
            pc.closeTheProgram(); bridge.stop(); open()
            XCTAssertEqual(macText, "secret", "at the next stream, \(which)")
            // The same, copied again.
            copyThere(); sync(4)
            XCTAssertNotEqual(macText, "secret", "what was copied there since, \(which)")
        } }
    }

    /// Sync turned off and on again in Settings, with nothing copied meanwhile:
    /// what the PC has is older than what is copied here from then on.
    func testWhatThePCHeldAsSyncWasTurnedOffAndOnIsNoNewer() {
        for picture in [false, true] { for refused in [false, true] {
            let which = "picture \(picture), refused \(refused)"
            pc = PC(); pc.marks = true
            if picture { pc.copyPicture(q) } else { pc.copy("words") }
            open()
            bridge.stop(); bridge.forgetHandledCopies(); bridge.start(resuming: true); sync(2)
            pc.refuses = refused
            mac("mine", pw: !refused); sync(3)
            XCTAssertEqual(macText, "mine", "precondition, \(which)")
            if refused { pc.seq += 1 } else { pc.closeTheProgram() }
            sync(4)
            XCTAssertEqual(macText, "mine", which)
        } }
    }

    /// A picture that cannot be read, and then another by a program that is
    /// gone at once: the host cannot tell them apart, and says it is the same.
    func testAPictureAfterOneThatCannotBeReadComes() {
        pc.marks = true; pc.copy("words"); open()
        pc.copyPicture(q); pc.unreadable = true; sync(4)
        let second = Self.tinyPNG(wide: 4)
        pc.copyPicture(second); pc.unreadable = false; pc.left = true; sync(4)
        XCTAssertEqual(board.data(forType: .png), second + Data([0]))
        // Nor can the next stream.
        pc.copyPicture(q); pc.unreadable = true; sync(4)
        open()
        let third = Self.tinyPNG(wide: 5)
        pc.copyPicture(third); pc.unreadable = false; pc.left = true; sync(4)
        XCTAssertEqual(board.data(forType: .png), third + Data([0]))
    }

    /// The same picture as sync is turned off and on: it was there before.
    func testAPictureThatCannotBeReadStaysThereOnceSyncWasOff() {
        pc.marks = true; pc.copy("words"); open()
        pc.copyPicture(q); pc.unreadable = true; sync(4)
        bridge.stop(); bridge.forgetHandledCopies(); bridge.start(resuming: true); sync(2)
        pc.unreadable = false; pc.closeTheProgram(); sync(3)
        XCTAssertEqual(macText, "words")
    }

    /// A picture on its way here as a password is copied here: it is older,
    /// and is not asked for again if it does not come.
    func testAPictureThatDidNotComeAtOnceDoesNotGoOverAPassword() {
        for (closed, retried) in [(false, false), (true, false), (false, true), (true, true)] {
            let which = "its program closed \(closed), asked for twice \(retried)"
            pc = PC(); pc.marks = true; pc.copy("words"); open()
            pc.copyPicture(q); pc.unreadable = true
            sync(retried ? 4 : 1)
            XCTAssertEqual(pc.pulls, retried ? 2 : 1, "precondition, \(which)")
            mac("secret", pw: true)
            pc.unreadable = false
            if closed { pc.closeTheProgram() }
            sync(4)
            XCTAssertEqual(macText, "secret", which)
        }
    }

    /// The same with the stream replaced as soon as the password was seen.
    func testAPictureThatDidNotComeAtOnceDoesNotGoOverAPasswordAtTheNextStream() {
        pc.marks = true; pc.copy("words"); open()
        pc.copyPicture(q); pc.unreadable = true; sync(1)
        mac("secret", pw: true); bridge.syncNow(); drain()
        pc.unreadable = false; open()
        XCTAssertEqual(macText, "secret")
    }

    /// A copy the PC refused, after a picture there that did not come at once:
    /// what was copied there since stays.
    func testACopyRefusedAfterAPictureThatDidNotComeLooksFirst() {
        pc.marks = true; pc.copy("words"); open()
        pc.copyPicture(q); pc.unreadable = true; sync(1)
        pc.refuses = true; mac("X"); sync(1)
        pc.refuses = false; pc.copy("newer"); sync(4)
        XCTAssertEqual(pc.text, "newer"); XCTAssertEqual(macText, "newer")
    }

    /// The picture that crossed last, copied again once the PC has one that
    /// cannot come here: the PC does not hold it any more.
    func testTheSamePictureGoesAgainAfterOneThatCannotBeRead() {
        pc.marks = true; pc.copy("words"); open()
        macPicture(); sync(3)
        pc.copyPicture(q); pc.unreadable = true; sync(4)
        macPicture(); sync(4)
        XCTAssertEqual(pc.writes.count, 2)
    }

    /// A picture that was never read, from before sync or since, is older than
    /// a password copied here after it, however often its number moves, and at
    /// the next stream.
    func testAPictureThatWasNeverReadIsNoNewerWhenItsProgramIsClosed() {
        for (before, reopened) in [(true, false), (true, true), (false, false), (false, true)] {
            let which = "from before sync \(before), another stream \(reopened)"
            pc = PC(); pc.marks = true
            if before {
                pc.copyPicture(q); pc.busy = 1; open(resuming: true)
            } else {
                pc.copy("words"); open()
                pc.copyPicture(q); pc.unreadable = true; sync(4)
            }
            mac("secret", pw: true); sync(2)
            if reopened { open() }
            pc.unreadable = false
            for _ in 0..<2 { pc.closeTheProgram(); sync(3) }
            XCTAssertEqual(macText, "secret", which)
        }
    }

    /// Sync is turned off and on while the PC is still being asked, or a
    /// picture is on its way there or here: what comes of it is not applied.
    func testAnAnswerFromBeforeSyncWasTurnedOffSaysNothing() {
        for request in ["read", "picture there", "words there", "picture here", "picture here, nothing since"] {
            pc = PC(); pc.marks = true; pc.copy("words")
            var late: [() -> Void] = [], holds = false
            // The picture alone, not the answer that says there is one.
            let here = request.hasPrefix("picture here")
            func later(_ answer: @escaping () -> Void) { if holds, !here { late.append(answer) } else { answer() } }
            var host = pc.host
            let (read, write, readImage, writeImage) = (host.read, host.write, host.readImage, host.writeImage)
            host.read = { since, done in read(since) { answer in later { done(answer) } } }
            host.write = { text, done in write(text) { answer in later { done(answer) } } }
            host.writeImage = { png, done in writeImage(png) { answer in later { done(answer) } } }
            host.readImage = { number, done in readImage(number) { png in if holds { late.append { done(png) } } else { done(png) } } }
            bridge?.stop()
            bridge = ClipboardBridge(host: host, pasteboard: board, settleTime: 0, polls: false) { true }
            bridge.start(resuming: false); sync(2)
            switch request {
            case "picture there": macPicture()
            case "words there": mac("mine")
            case "picture here", "picture here, nothing since": pc.copyPicture(q)
            default: break
            }
            holds = true; bridge.syncNow(); drain(); drain(); drain()
            XCTAssertEqual(late.count, 1, "precondition, \(request)")
            bridge.stop(); bridge.forgetHandledCopies()
            if request.hasSuffix("there") { pc.copy("copied while it was off") }
            let expected = request.hasSuffix("since") ? "words" : "secret"
            if expected == "secret" { mac("secret", pw: true) }
            bridge.start(resuming: true)
            holds = false
            late.forEach { $0() }
            sync(3)
            XCTAssertEqual(macText, expected, request)
            pc.closeTheProgram(); sync(3)
            XCTAssertEqual(macText, expected, "\(request), and the program was closed")
        }
    }

    /// Sync is turned on over a picture on the PC, which refuses the first
    /// copy it is sent. It is asked for its mark while it can still be.
    func testAPictureFromBeforeSyncWasTurnedOnIsNoNewer() {
        for marks in [false, true] {
            pc = PC(); pc.marks = marks; pc.copyPicture(q)
            open(resuming: true)
            pc.refuses = true; pc.busy = 100; mac("X")
            let copy = board.changeCount
            sync(3)
            pc.seq += 1; pc.busy = 0; sync(4)
            XCTAssertEqual(board.changeCount, copy, "marks \(marks)")
            XCTAssertEqual(pc.pulls, 0)
        }
    }

    /// A program holds the PC's clipboard from the start, so that the picture
    /// is never asked for its mark, and then it is closed.
    func testAPictureThatCouldNotBeAskedForIsNoNewerWhenItsProgramIsClosed() {
        pc.marks = true; pc.copyPicture(q); pc.busy = 100
        open(resuming: true)
        pc.refuses = true; mac("X")
        let copy = board.changeCount
        sync(3)
        pc.closeTheProgram(); sync(4)
        XCTAssertEqual(board.changeCount, copy)
        XCTAssertEqual(pc.pulls, 0)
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
            let new = Self.tinyPNG(wide: 4)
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
        macPicture(); sync(6)
        XCTAssertEqual(pc.marksAsked, 1, "one that does not say whose it is, once")
        pc = PC(); pc.marks = true; pc.copy("old"); open(); macPicture(wide: 3); sync(6)
        XCTAssertEqual(pc.marksAsked, 0, "one that says so, never")
        pc.copyPicture(q)
        pc.marks = true; mac("first"); bridge.stop(); pc.refuses = true; pc.busy = 100
        // Longer than the slowest Mac takes over these: its own is a second.
        open(markPause: 3600); sync(12)
        XCTAssertEqual(pc.marksAsked, 1, "asked again only after a while")
        XCTAssertGreaterThan(ClipboardBridge.markPause(1), 0.5)
        XCTAssertLessThan(ClipboardBridge.markPause(1), ClipboardBridge.markPause(3))
        XCTAssertLessThanOrEqual(ClipboardBridge.markPause(1000), 30)
    }

    /// The PC's clipboard was held open by a program for as long as it was
    /// asked, and then no more.
    func testAMarkIsStillLearnedAfterManyBusyAnswers() {
        pc.marks = true; pc.copy("old"); open(); bridge.stop()
        pc.copyPicture(q); pc.refuses = true; mac("X"); pc.busy = 6
        bridge = ClipboardBridge(host: pc.host, pasteboard: board, settleTime: 0, polls: false) { true }
        bridge.markPause = { _ in 0 }
        bridge.start(resuming: false); sync(12)
        XCTAssertEqual(pc.pulls, 0, "precondition")
        XCTAssertEqual(pc.marksAsked, 7)
        pc.seq += 1; sync(3)
        XCTAssertEqual(macText, "X")
    }

    /// Held open for longer than it takes to ask five times in a row.
    func testAPictureIsNotAskedForItsMarkAllTheTime() {
        pc.copyPicture(q); open(); bridge.markPause = { _ in 3600 }
        pc.refuses = true; mac("X"); sync(4)
        pc.seq += 1; pc.busy = 1000
        let asked = pc.marksAsked
        sync(30)
        XCTAssertEqual(pc.marksAsked, asked + 1)
        XCTAssertEqual(macText, "X")
    }

    /// Switch App right after a picture went, to a PC that does not say whose
    /// it is: the next stream learns its mark.
    func testTheMacsPictureIsKnownToTheNextStream() {
        pc.copy("old"); open(); pc.busy = 1000; bridge.markPause = { _ in 3600 }; macPicture(); sync(3)
        XCTAssertTrue(pc.ours, "precondition")
        pc.busy = 0; open(); sync(2)
        pc.down = true; mac("X"); sync(3); pc.seq += 1; pc.down = false
        bridge.hostCameBack(); sync(4)
        XCTAssertEqual(macText, "X"); XCTAssertEqual(pc.text, "X")
    }

    /// The PC had q, then the Mac's copy, whose answer was lost, and then q
    /// again: that is newer, though the Mac's was refused as it went once more.
    func testWhatWasThereBeforeACopyWhoseAnswerWasLostIsNewWhenCopiedAgain() {
        for marks in [false, true] {
            pc = PC(); pc.marks = marks; pc.copyPicture(q); open()
            pc.loses = true; mac("A"); sync(2)
            XCTAssertEqual(pc.text, "A", "precondition")
            pc.down = false; pc.refuses = true; bridge.hostCameBack(); sync(4)
            pc.copyPicture(q); sync(3)
            XCTAssertEqual(board.data(forType: .png), q + Data([0]), "marks \(marks)")
        }
    }

    /// Something newer copied here while the PC's picture is asked for its
    /// mark: known from before, it is not fetched.
    func testAPictureKnownFromBeforeIsNotFetchedForACopyMadeMeanwhile() {
        pc.copyPicture(q); open(); pc.refuses = true; mac("X"); sync(4)
        let pulls = pc.pulls
        pc.seq += 1; pc.refuses = false
        pc.asked = { [unowned self] in mac("Y"); pc.asked = nil }
        sync(4)
        XCTAssertNil(pc.asked, "precondition")
        XCTAssertEqual(pc.pulls, pulls)
        XCTAssertEqual(pc.text, "Y")
    }

    /// The number moves and the mark cannot be had at once: that is no answer,
    /// not a new picture. One that can never be had is brought over in the end.
    func testAPictureThatIsNotNamedAtOnceIsNoNewer() {
        for marks in [false, true] { for back in [false, true] {
            pc = PC(); pc.marks = marks; pc.copyPicture(q); open()
            bridge.markPause = { _ in 0 }
            XCTAssertEqual(pc.pulls, 1, "precondition")
            pc.refuses = true; mac("X"); sync(4)
            if back { pc.refuses = false; bridge.hostCameBack() }
            pc.seq += 1; pc.busy = 2; sync(6)
            XCTAssertEqual(macText, "X", "marks \(marks), back \(back)")
            pc.refuses = false; bridge.hostCameBack(); sync(4)
            XCTAssertEqual(pc.text, "X", "marks \(marks), back \(back)")
        } }
        pc = PC(); pc.copyPicture(q); open(); pc.refuses = true; mac("X"); sync(4)
        bridge.markPause = { _ in 0 }
        let other = Self.tinyPNG(wide: 6)
        pc.copyPicture(other); pc.busy = 1000; sync(30)
        XCTAssertEqual(board.data(forType: .png), other + Data([0]))
    }

    /// The Mac's picture is on a PC that does not say whose it is, and the
    /// connection goes before the next copy.
    func testTheMacsPictureIsNotNewerThanACopyMissedAfterIt() {
        for dropped in [true, false] {
            pc = PC(); pc.copy("old"); open(); macPicture(); sync(3)
            XCTAssertTrue(pc.ours, "precondition")
            if dropped { pc.down = true } else { pc.refuses = true }
            mac("X"); sync(dropped ? 3 : 1)
            pc.seq += 1; pc.down = false
            if dropped { bridge.hostCameBack() }
            sync(4)
            XCTAssertEqual(macText, "X", "dropped \(dropped)")
            pc.refuses = false; bridge.hostCameBack(); sync(4)
            XCTAssertEqual(pc.text, "X", "dropped \(dropped)")
        }
    }

    /// The same, with the answer to the picture lost with the connection.
    func testAPictureTakenWithItsAnswerLostIsKnownFromThenOn() {
        pc.copy("old"); open(); pc.loses = true; macPicture(); sync(3)
        XCTAssertNotNil(pc.png, "precondition")
        mac("X"); sync(3); pc.down = false; pc.refuses = true; bridge.hostCameBack(); sync(5)
        pc.seq += 1; sync(3)
        XCTAssertEqual(macText, "X")
        pc.refuses = false; bridge.hostCameBack(); sync(4)
        XCTAssertEqual(pc.text, "X")
    }

    /// The same picture kept, refused when it went again, where another was known.
    func testAPictureTakenWithItsAnswerLostStaysAsItIsHereWhenTheNumberMoves() {
        pc.copyPicture(q); open()
        pc.loses = true; macPicture(); sync(3)
        let copied = board.changeCount
        XCTAssertNotEqual(pc.png, q, "precondition")
        pc.down = false; pc.refuses = true; bridge.hostCameBack(); sync(5)
        for _ in 0..<3 { pc.seq += 1; sync(3) }
        XCTAssertEqual(board.changeCount, copied, "its own picture was brought back over it")
    }

    /// Known from having been brought over, and not asked for before.
    func testAPictureBroughtOverIsKnownAfterADrop() {
        pc.marks = true; pc.copyPicture(q); open()
        pc.down = true; mac("X"); sync(3); pc.seq += 1; pc.down = false
        bridge.hostCameBack(); sync(4)
        XCTAssertEqual(macText, "X"); XCTAssertEqual(pc.text, "X")
    }

    /// Two screenshots can be as long as each other and start alike.
    func testALargePicturesMarkCoversItsEnd() {
        let one = Data(repeating: 1, count: AgentConnection.transferChunkBytes + 1000)
        var other = one
        other[other.count - 20] = 2
        XCTAssertNotEqual(AgentConnection.pictureMark(of: one), AgentConnection.pictureMark(of: other))
        let slice = (Data([9]) + one).dropFirst()
        XCTAssertEqual(AgentConnection.pictureMark(of: one), AgentConnection.pictureMark(of: slice))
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
