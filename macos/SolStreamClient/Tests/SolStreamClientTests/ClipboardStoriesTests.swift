import AppKit
import XCTest
@testable import AgentChannel
@testable import SolStreamClient

/// Two PCs, one Mac, and copies that a PC refuses: whichever is the newest is
/// what a paste gives, and no copy is lost under an older one.
final class ClipboardStoriesTests: XCTestCase {
    /// A PC with a clipboard that behaves as Windows' and the host do.
    final class PC {
        let name: String
        var seq = 100
        var text = ""
        var rich = AgentConnection.RichText()
        var ours = false
        var refuses = false
        var marks = true
        var writes: [(text: String, ok: Bool)] = []
        init(_ name: String) { self.name = name }
        func copy(_ t: String, _ r: AgentConnection.RichText = .init()) {
            text = t; rich = r; ours = false; seq += 3
        }
        func take(_ t: String, _ r: AgentConnection.RichText, _ done: (Int?) -> Void) {
            writes.append((t, !refuses))
            guard !refuses else { return done(nil) }
            text = t.replacingOccurrences(of: "\r\n", with: "\n")
            rich = r.html.map { .init(html: $0.contains("<!--S-->") ? $0 : "<!--S-->" + $0) } ?? .init()
            ours = true
            seq += 2
            done(seq)
            seq += 1    // moves again as it is closed
        }
        var host: ClipboardBridge.Host {
            .init(read: { [unowned self] since, done in
                    if since == self.seq {
                        return done(.init(text: "", sequence: self.seq, isUnchanged: true, wasTruncated: false, isPrivate: false))
                    }
                    done(.init(text: self.text, sequence: self.seq, isUnchanged: false, wasTruncated: false, isPrivate: false,
                               rich: self.rich, isOurs: self.marks ? self.ours : nil))
                  },
                  write: { [unowned self] t, done in self.take(t, .init(), done) },
                  writeRich: { [unowned self] t, r, done in self.take(t, r, done) },
                  name: name)
        }
    }

    var board: NSPasteboard!
    var bridge: ClipboardBridge?
    var keyboard = false
    var office: PC!, home: PC!

    override func setUp() {
        board = NSPasteboard(name: .init("SolStream.tests.\(UUID().uuidString)"))
        office = PC("office-pc"); home = PC("home-pc"); keyboard = false
    }
    override func tearDown() { bridge?.stop(); bridge = nil; board.releaseGlobally() }

    func drain() {
        let e = expectation(description: "d"); DispatchQueue.main.async { e.fulfill() }
        wait(for: [e], timeout: 2)
    }
    func open(_ pc: PC, resuming: Bool = false) {
        bridge?.stop()
        bridge = ClipboardBridge(host: pc.host, pasteboard: board, settleTime: 0, polls: false) {
            [unowned self] in self.keyboard }
        bridge!.start(resuming: resuming)
    }
    func sync(_ n: Int = 1) { for _ in 0..<n { bridge?.syncNow(); drain(); drain() } }
    func mac(_ t: String, html: String? = nil) {
        board.clearContents(); board.setString(t, forType: .string)
        if let html { board.setString(html, forType: .html) }
    }
    var macText: String? { board.string(forType: .string) }

    /// Refused, and something newer copied there between two of its streams.
    func testSomethingNewerOnThePCThatRefusedIsKept() {
        office.copy("old"); keyboard = true
        open(office); sync(2)
        office.refuses = true; mac("X"); sync(3)
        bridge?.stop()
        office.refuses = false; office.copy("newer Z")
        open(office); sync(3)
        XCTAssertEqual(office.text, "newer Z", "the refused copy went over a newer one")
    }

    /// Home looked at, the office refusing once more, then a copy made at home.
    func testACopyAtHomeComesAfterTheOfficeRefusedAgain() {
        home.copy("home old"); keyboard = true
        open(office); sync(2); office.refuses = true; mac("X"); sync(3)
        open(home); sync(2)
        XCTAssertEqual(macText, "X", "precondition")
        open(office); sync(3)
        home.copy("home new")
        open(home); sync(3)
        XCTAssertEqual(macText, "home new", "the copy made at home never came")
    }

    /// Its number moves with nothing copied there.
    func testWhatHomeHeldAllAlongStaysThereWhenItsNumberMoves() {
        home.copy("home old"); keyboard = true
        open(office); sync(2); office.refuses = true; mac("X"); sync(3)
        open(home); sync(2)
        XCTAssertEqual(macText, "X", "precondition")
        home.seq += 1
        sync(2)
        XCTAssertEqual(macText, "X", "an old copy at home went over the refused one")
    }

    /// The same, between two of its streams.
    func testWhatHomeHeldAllAlongStaysThereAtItsNextStream() {
        home.copy("home old"); keyboard = true
        open(office); sync(2); office.refuses = true; mac("X"); sync(3)
        open(home); sync(2)
        XCTAssertEqual(macText, "X", "precondition")
        home.seq += 1
        open(home); sync(2)
        XCTAssertEqual(macText, "X", "an old copy at home went over the refused one")
    }

    /// The PC's clipboard is held from the start, and is then read at last.
    func testACopyRefusedBeforeAnythingWasReadIsKept() {
        office.copy("office old"); keyboard = true; office.refuses = true
        open(office); mac("X"); sync(3)
        XCTAssertEqual(macText, "X", "what the PC held all along went over the Mac's newer copy")
    }

    /// Taken by the office, and replaced here by what home held as it opened.
    func testTheMacsCopyComesBackFromThePCThatTookIt() {
        home.copy("home old"); keyboard = true
        open(office); sync(2); mac("X"); sync(3)
        XCTAssertEqual(office.text, "X", "precondition")
        open(home); sync(2)
        XCTAssertEqual(macText, "home old", "precondition: by design on opening")
        open(office); sync(3)
        XCTAssertEqual(macText, "X", "the office has X, the Mac has something older, and it stays so")
    }

    /// The number of the PC's clipboard moves over words that came from it.
    func testWhatWasBroughtBeforeIsNotNewerThanARefusedCopy() {
        office.copy("office old"); keyboard = true
        open(office); sync(2)
        XCTAssertEqual(macText, "office old", "precondition")
        office.refuses = true; mac("X"); sync(3)
        office.seq += 1
        sync(2)
        XCTAssertEqual(macText, "X")
        office.refuses = false
        bridge?.hostCameBack(); sync(3)
        XCTAssertEqual(office.text, "X", "and it goes when the PC takes it")
    }

    /// Copied again there after one it took, they are.
    func testWordsCopiedAgainAfterOthersCome() {
        office.copy("a word"); keyboard = true
        open(office); sync(2)
        mac("X"); sync(2)
        XCTAssertEqual(office.text, "X", "precondition")
        office.copy("a word")
        sync(2)
        XCTAssertEqual(macText, "a word")
    }

    /// The PC was restarted meanwhile: another number, and nothing on it.
    func testARestartedPCStillGetsTheCopyItMissed() {
        office.copy("old"); keyboard = true
        open(office); sync(2)
        office.refuses = true; mac("X"); sync(3)
        office.copy("")
        office.seq = 1
        office.refuses = false
        bridge?.hostCameBack(); sync(3)
        XCTAssertEqual(office.text, "X")
        XCTAssertEqual(macText, "X")
    }

    /// Sync turned on in Settings, and the same words copied again on the PC.
    func testTheSameWordsCopiedAgainComeAfterSyncIsTurnedOn() {
        mac("mac old"); office.copy("A"); keyboard = true
        open(office, resuming: true); sync(2)
        XCTAssertEqual(macText, "mac old", "precondition")
        office.copy("A"); sync(3); office.copy("A"); sync(3)
        XCTAssertEqual(macText, "A", "copied twice on the PC since sync came on, never came")
    }

    /// The same after a password was copied here between two streams.
    func testTheSameWordsCopiedAgainComeAfterAPassword() {
        office.copy("A"); keyboard = true
        open(office); sync(2); bridge?.stop()
        board.clearContents(); board.setString("pw", forType: .string)
        board.setString("", forType: .init("org.nspasteboard.ConcealedType"))
        office.copy("B")
        open(office); sync(3)
        XCTAssertEqual(macText, "pw", "precondition")
        office.copy("B"); sync(3)
        XCTAssertEqual(macText, "B")
    }

    /// Refused once, with its other try to come, and then something copied there.
    func testACopyRefusedOnceDoesNotGoOverSomethingNewer() {
        office.copy("old"); keyboard = true
        open(office); sync(2)
        office.refuses = true; mac("X"); sync(1)
        XCTAssertEqual(office.writes.count, 1, "precondition")
        keyboard = false
        office.copy("Z"); office.refuses = false
        bridge?.hostCameBack()
        keyboard = true; sync(3)
        XCTAssertEqual(office.text, "Z", "a refused copy went over a newer one")
    }

    /// The same, with its stream closed and opened between.
    func testACopyRefusedOnceDoesNotGoOverSomethingNewerAtTheNextStream() {
        office.copy("old"); keyboard = true
        open(office); sync(2)
        office.refuses = true; mac("X"); sync(1)
        XCTAssertEqual(office.writes.count, 1, "precondition")
        bridge?.stop(); office.refuses = false; office.copy("Z")
        open(office); sync(3)
        XCTAssertEqual(office.text, "Z")
    }

    /// The PC came back without the keyboard here, and then another app was opened.
    func testACopyMissedDoesNotGoOverSomethingNewerAfterSwitchApp() {
        office.copy("old"); keyboard = true
        open(office); sync(2)
        office.refuses = true; mac("X"); sync(3)
        keyboard = false; office.refuses = false; office.copy("Z")
        bridge?.hostCameBack(); sync(1)
        open(office); keyboard = true; sync(3)
        XCTAssertEqual(office.text, "Z")
    }

    /// A host that does not say whose its copy is has an earlier one of this Mac's.
    func testTheMacsEarlierCopyIsNotNewerThanTheOneRefused() {
        office.marks = false
        office.copy("old"); keyboard = true
        open(office); sync(2)
        mac("W"); sync(1); sync(2)
        XCTAssertEqual(office.text, "W")
        office.refuses = true; mac("X"); sync(3)
        office.seq += 1 // moves with nothing copied
        office.refuses = false
        bridge?.hostCameBack(); sync(3)
        XCTAssertEqual(macText, "X", "the Mac's own older copy came back over its newer one")
        XCTAssertEqual(office.text, "X")
    }

    /// The same, before the PC was read again.
    func testTheMacsEarlierCopyIsNotNewerBeforeThePCIsReadAgain() {
        office.marks = false
        office.copy("old"); keyboard = true
        open(office); sync(2)
        mac("W")
        bridge?.syncNow(); drain()   // written; not read since
        XCTAssertEqual(office.text, "W")
        office.refuses = true; mac("X"); sync(3)
        XCTAssertEqual(macText, "X", "already replaced before hostCameBack")
        office.refuses = false
        bridge?.hostCameBack(); sync(3)
        XCTAssertEqual(macText, "X")
        XCTAssertEqual(office.text, "X")
    }

    /// Back while the answer to the copy is still out, which is then a refusal.
    func testACopyRefusedAsThePCComesBackDoesNotGoOverSomethingNewer() {
        var pending: [(Int?) -> Void] = [], takes = false
        let pc = office!
        pc.copy("old")
        var h = pc.host
        h.write = { t, d in if takes { pc.take(t, .init(), d) } else { pending.append(d) } }
        keyboard = true
        bridge = ClipboardBridge(host: h, pasteboard: board, settleTime: 0, polls: false) { true }
        bridge!.start(resuming: false); sync(2)
        mac("X"); sync(1)
        XCTAssertEqual(pending.count, 1, "precondition")
        pc.copy("Z")
        bridge!.hostCameBack()
        takes = true
        pending.removeFirst()(nil); drain(); drain()
        sync(3)
        XCTAssertEqual(pc.text, "Z", "a refused copy went over a newer one")
    }

    /// A picture of this Mac's, whose number moves as the PC's clipboard is
    /// closed, on a host that does not say whose it is.
    func testTheMacsPictureIsNotNewerThanTheCopyRefusedAfterIt() {
        var seq = 100, held = "old", picture = false, refuses = false
        let pc = ClipboardBridge.Host(
            read: { since, done in
                done(.init(text: since == seq || picture ? "" : held, sequence: seq, isUnchanged: since == seq,
                           wasTruncated: false, isPrivate: false, hasImage: since != seq && picture))
            },
            write: { text, done in
                guard !refuses else { return done(nil) }
                held = text; picture = false; seq += 2; done(seq); seq += 1
            },
            readImage: { _, done in done(Data([1, 2, 3])) },
            writeImage: { _, done in picture = true; seq += 2; done(seq); seq += 1 },
            name: "old-host")
        keyboard = true
        bridge = ClipboardBridge(host: pc, pasteboard: board, settleTime: 0, polls: false) { true }
        bridge!.start(resuming: false); sync(2)
        let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        board.clearContents()
        board.setData(image.representation(using: .png, properties: [:])!, forType: .png)
        bridge?.syncNow(); drain()
        XCTAssertTrue(picture, "precondition")
        refuses = true; mac("X"); sync(3)
        XCTAssertEqual(macText, "X", "its own picture came back over a newer copy")
        refuses = false; bridge?.hostCameBack(); sync(3)
        XCTAssertEqual(held, "X")
        XCTAssertFalse(picture)
    }
}
