import AppKit
import XCTest
@testable import AgentChannel
@testable import SolStreamClient

/// When the clipboard bridge talks to the host, and what it does with the
/// answers. Against a stand-in host and a pasteboard of the test's own, never
/// the general one the person is using.
final class ClipboardBridgeTests: XCTestCase {

    /// Records what the bridge asks, and answers when the test says so.
    private final class FakeHost {
        var reads: [Int?] = []
        var writes: [String] = []
        /// The formatting each write carried; empty for a plain one.
        var richWrites: [AgentConnection.RichText] = []
        var imageReads: [Int] = []
        var imageWrites: [Data] = []
        /// Which PC it is; with none, a bridge passes nothing to the next.
        var name: String?
        private(set) var pendingReads: [(AgentConnection.RemoteClipboard?) -> Void] = []
        private var pendingWrites: [(Int?) -> Void] = []
        private var pendingImageReads: [(Data?) -> Void] = []
        private var pendingImageWrites: [(Int?) -> Void] = []

        var host: ClipboardBridge.Host {
            ClipboardBridge.Host(
                read: { [unowned self] since, completion in
                    self.reads.append(since)
                    self.pendingReads.append(completion)
                },
                write: { [unowned self] text, completion in
                    self.writes.append(text)
                    self.pendingWrites.append(completion)
                },
                readImage: { [unowned self] sequence, completion in
                    self.imageReads.append(sequence)
                    self.pendingImageReads.append(completion)
                },
                writeImage: { [unowned self] png, completion in
                    self.imageWrites.append(png)
                    self.pendingImageWrites.append(completion)
                },
                writeRich: { [unowned self] text, rich, completion in
                    self.writes.append(text)
                    self.richWrites.append(rich)
                    self.pendingWrites.append(completion)
                },
                name: name)
        }

        var isWaiting: Bool {
            !pendingReads.isEmpty || !pendingWrites.isEmpty
                || !pendingImageReads.isEmpty || !pendingImageWrites.isEmpty
        }

        func answerRead(text: String = "", sequence: Int, unchanged: Bool = false,
                        isPrivate: Bool = false, hasImage: Bool = false,
                        rich: AgentConnection.RichText = AgentConnection.RichText(),
                        ours: Bool? = nil) {
            guard !pendingReads.isEmpty else { return XCTFail("no read to answer") }
            pendingReads.removeFirst()(AgentConnection.RemoteClipboard(
                text: text, sequence: sequence, isUnchanged: unchanged,
                wasTruncated: false, isPrivate: isPrivate, hasImage: hasImage, rich: rich,
                isOurs: ours))
        }

        func answerImageRead(_ png: Data?) {
            guard !pendingImageReads.isEmpty else { return XCTFail("no picture read to answer") }
            pendingImageReads.removeFirst()(png)
        }

        func answerImageWrite(sequence: Int?) {
            guard !pendingImageWrites.isEmpty else { return XCTFail("no picture write to answer") }
            pendingImageWrites.removeFirst()(sequence)
        }

        func failRead() {
            guard !pendingReads.isEmpty else { return XCTFail("no read to fail") }
            pendingReads.removeFirst()(nil)
        }

        func answerWrite(sequence: Int?) {
            guard !pendingWrites.isEmpty else { return XCTFail("no write to answer") }
            pendingWrites.removeFirst()(sequence)
        }
    }

    private var fake: FakeHost!
    private var pasteboard: NSPasteboard!
    private var bridge: ClipboardBridge!
    /// Whether one of the stream's windows has the keyboard.
    private var streamHasKeyboard = false

    override func setUp() {
        super.setUp()
        fake = FakeHost()
        pasteboard = NSPasteboard(name: NSPasteboard.Name("SolStream.tests.\(UUID().uuidString)"))
        streamHasKeyboard = false
        // A copy that need not settle: the tests about settling build their own.
        bridge = makeBridge(settleTime: 0)
    }

    /// - Parameter polls: whether it looks by itself. Not unless that is what
    ///   is tested: on a busy Mac it came between two steps of a test, and
    ///   asked the host something the test never answers.
    private func makeBridge(settleTime: TimeInterval, polls: Bool = false) -> ClipboardBridge {
        ClipboardBridge(host: fake.host, pasteboard: pasteboard, settleTime: settleTime, polls: polls) {
            [unowned self] in self.streamHasKeyboard
        }
    }

    override func tearDown() {
        bridge.stop()
        bridge = nil
        pasteboard.releaseGlobally()
        pasteboard = nil
        fake = nil
        super.tearDown()
    }

    /// Run what the bridge queued on the main queue for an answer.
    private func settle() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
    }

    /// Let time pass with the main run loop turning, so the bridge's timers
    /// fire.
    private func letTimePass(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func copyOnTheMac(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// An image, which has no text on the pasteboard at all.
    private func copyAnImageOnTheMac() {
        pasteboard.clearContents()
        pasteboard.setData(Data([0x89, 0x50, 0x4E, 0x47]), forType: .png)
    }

    /// Copied the way a password manager copies: marked concealed.
    private func copyAPasswordOnTheMac(_ text: String) {
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pasteboard.writeObjects([item])
    }

    // MARK: - Formatting

    /// Copied formatted, as Safari or Notes copy: text, HTML and RTF.
    private func copyFormattedOnTheMac(_ text: String, html: String?, rtf: String?) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if let html { pasteboard.setString(html, forType: .html) }
        if let rtf { pasteboard.setData(Data(rtf.utf8), forType: .rtf) }
    }

    func testAFormattedMacCopyTakesItsFormattingToThePC() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyFormattedOnTheMac("bold", html: "<b>bold</b>", rtf: "{\\rtf1 {\\b bold}}")
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["bold"])
        XCTAssertEqual(fake.richWrites,
                       [AgentConnection.RichText(html: "<b>bold</b>", rtf: "{\\rtf1 {\\b bold}}")])
    }

    /// Plain text stays plain: no formatting to send, so the plain write.
    func testAPlainMacCopySendsNoFormatting() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("plain")
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["plain"])
        XCTAssertEqual(fake.richWrites, [])
    }

    /// Formatting too big for the channel stays behind; the text still goes.
    func testFormattingOverTheBudgetIsLeftBehind() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        let huge = "<p>" + String(repeating: "x", count: AgentConnection.maxRichClipboardBytes) + "</p>"
        copyFormattedOnTheMac("x", html: huge, rtf: "{\\rtf1 x}")
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["x"])
        XCTAssertEqual(fake.richWrites, [AgentConnection.RichText(html: nil, rtf: "{\\rtf1 x}")])
    }

    /// The PC's formatted copy arrives with its HTML and RTF beside the text.
    func testAFormattedPCCopyArrivesFormatted() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        bridge.syncNow()
        fake.answerRead(text: "", sequence: 1)
        settle()
        streamHasKeyboard = false
        bridge.syncNow()
        fake.answerRead(text: "table", sequence: 2,
                        rich: AgentConnection.RichText(html: "<table><tr><td>table</td></tr></table>",
                                                       rtf: "{\\rtf1 table}"))
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "table")
        XCTAssertEqual(pasteboard.string(forType: .html),
                       "<meta charset=\"utf-8\"><table><tr><td>table</td></tr></table>")
        XCTAssertEqual(pasteboard.data(forType: .rtf).flatMap { String(data: $0, encoding: .ascii) },
                       "{\\rtf1 table}")
    }

    /// HTML from the PC is UTF-8 and says nothing about it; AppKit reads it as
    /// Latin-1 unless told. Checked by reading it back as AppKit does.
    func testPCHtmlKeepsItsAccents() throws {
        ClipboardBridge.put(AgentConnection.RichText(html: "<b>café — “q”</b>"), on: pasteboard)
        let html = try XCTUnwrap(pasteboard.data(forType: .html))
        let read = try NSAttributedString(data: html, options: [.documentType: NSAttributedString.DocumentType.html],
                                          documentAttributes: nil)
        XCTAssertEqual(read.string.trimmingCharacters(in: .whitespacesAndNewlines), "café — “q”")
        // One that declares its own is left as it is.
        let declared = "<meta charset='windows-1252'><p>x</p>"
        XCTAssertEqual(ClipboardBridge.declaringUTF8(declared), declared)
    }

    /// RTF travels as the ASCII it is written in; anything else is left out.
    func testOnlyAsciiRTFTravels() {
        let rich = AgentConnection.RichText(html: "<p>café</p>", rtf: "{\\rtf1 café}").travelling()
        XCTAssertEqual(rich.html, "<p>café</p>")
        XCTAssertNil(rich.rtf)
        XCTAssertTrue(AgentConnection.RichText(html: "", rtf: nil).travelling().isEmpty)
    }

    // MARK: - Mac to PC

    /// The case that pasted the old clipboard: copied in another application,
    /// then ⌘Tab to the stream and ⌘V. The copy waits while the stream does not
    /// have the keyboard, and goes the moment it does — not a tick later.
    func testAHeldMacCopyGoesTheMomentTheStreamTakesTheKeyboard() {
        bridge.start(resuming: false)
        copyOnTheMac("copied in Safari")

        // Some other window of the Mac's taking the keyboard sends nothing.
        bridge.syncNow()
        XCTAssertEqual(fake.writes, [], "a copy made elsewhere went before the stream had the keyboard")
        XCTAssertEqual(fake.reads, [], "the PC's clipboard was asked for over a copy still to send")

        streamHasKeyboard = true
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["copied in Safari"])
    }

    func testTheMacsLinesReachThePCAsWindowsLines() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("one\ntwo")
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["one\r\ntwo"])
    }

    /// Measured against the host's budget as the Mac's lines, not Windows':
    /// those are a byte longer each, and a copy that fits would lose its tail.
    func testAMacCopyThatFitsTheBudgetIsSentWhole() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        // 256,000 bytes in the Mac's lines, 262,400 in Windows'.
        let text = String(repeating: String(repeating: "x", count: 39) + "\n", count: 6_400)
        XCTAssertLessThanOrEqual(text.utf8.count, AgentConnection.maxClipboardBytes)
        copyOnTheMac(text)
        bridge.syncNow()
        XCTAssertEqual(fake.writes.count, 1)
        XCTAssertGreaterThan(fake.writes.first?.utf8.count ?? 0, AgentConnection.maxClipboardBytes)
        XCTAssertEqual(fake.writes.first.map(ClipboardBridge.macLineEndings), text)
    }

    /// And one that does not fit is cut to the budget in the Mac's lines,
    /// then given Windows'.
    func testAMacCopyOverTheBudgetIsCutBeforeItGainsItsReturns() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        let text = String(repeating: String(repeating: "x", count: 39) + "\n", count: 8_000)
        copyOnTheMac(text)
        bridge.syncNow()
        let sent = fake.writes.first.map(ClipboardBridge.macLineEndings) ?? ""
        XCTAssertEqual(sent.utf8.count, AgentConnection.maxClipboardBytes)
        XCTAssertTrue(text.hasPrefix(sent))
    }

    /// A copy marked as a password's is never sent, keyboard or not.
    func testAPrivateMacCopyIsNeverSent() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyAPasswordOnTheMac("hunter2")
        bridge.syncNow()
        XCTAssertEqual(fake.writes, [])
    }

    // MARK: - A copy settling

    /// Not sent the moment it is first seen, but once it has kept its change
    /// count for the settle time.
    func testAMacCopyGoesOnceItHasSettled() {
        bridge = makeBridge(settleTime: 0.05)
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("settled")
        bridge.syncNow()
        XCTAssertEqual(fake.writes, [], "sent the moment it was seen")
        // Waited for rather than looked for after a tenth of a second, which a
        // busy CI machine can spend before it fires a timer.
        let deadline = Date().addingTimeInterval(5)
        while fake.writes.isEmpty, Date() < deadline { letTimePass(0.01) }
        XCTAssertEqual(fake.writes, ["settled"])
    }

    /// A password manager writes the text, then the marker, and the change
    /// count moves only at the first. Seen in between, a password looked like
    /// any other copy and went to the PC.
    func testAPasswordMarkedAMomentAfterItsTextIsNeverSent() {
        bridge = makeBridge(settleTime: 0.05)
        bridge.start(resuming: false)
        streamHasKeyboard = true
        pasteboard.clearContents()
        pasteboard.setString("hunter2", forType: .string)
        let changeCount = pasteboard.changeCount
        bridge.syncNow()

        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        XCTAssertEqual(pasteboard.changeCount, changeCount, "the marker moved the change count")
        letTimePass(0.15)
        bridge.syncNow()
        XCTAssertEqual(fake.writes, [])
    }

    /// A copy seen before the stream had the keyboard has settled by the time
    /// it does, and goes the moment the stream takes it.
    func testASettledCopyGoesTheMomentTheStreamTakesTheKeyboard() {
        bridge = makeBridge(settleTime: 0.05)
        bridge.start(resuming: false)
        copyOnTheMac("copied in Safari")
        bridge.syncNow()
        letTimePass(0.1)
        XCTAssertEqual(fake.writes, [])

        streamHasKeyboard = true
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["copied in Safari"])
    }

    /// The host's sequence number after our own write is adopted, so the next
    /// question carries it and the write is not read back as the PC's copy.
    func testOurOwnWriteIsNotReadBack() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("sent")
        bridge.syncNow()
        fake.answerWrite(sequence: 41)
        settle()

        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, 41)
        fake.answerRead(text: "sent", sequence: 42)
        settle()
        XCTAssertEqual(fake.writes, ["sent"], "the same text was sent twice")
    }

    // MARK: - PC to Mac

    /// The other half: ⌘C in the stream, ⌘Tab to Notes, ⌘V. Losing the
    /// keyboard asks the host at once, and its answer lands on the Mac with
    /// the Mac's line endings.
    func testGivingUpTheKeyboardBringsThePCsCopyOverAtOnce() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        bridge.syncNow()
        fake.answerRead(text: "", sequence: 1)
        settle()

        streamHasKeyboard = false
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, 1)
        fake.answerRead(text: "copied\r\non the PC", sequence: 2)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "copied\non the PC")
    }

    /// Marked private, the host's answer is passed over even with text in it:
    /// the flag is what says so, not the text being empty.
    func testAPrivateCopyOnThePCIsNotBroughtOver() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("what the Mac had")
        bridge.syncNow()
        fake.answerWrite(sequence: 6)
        settle()

        bridge.syncNow()
        fake.answerRead(text: "hunter2", sequence: 7, isPrivate: true)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "what the Mac had")
    }

    /// A copy made on the Mac while the PC's answer was on its way is the
    /// newer of the two, and the answer does not overwrite it.
    func testAnAnswerDoesNotOverwriteAMacCopyMadeWhileItWasOnItsWay() {
        bridge.start(resuming: false)
        bridge.syncNow()
        copyOnTheMac("copied in Safari")
        fake.answerRead(text: "copied on the PC before", sequence: 5)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "copied in Safari")

        // And it goes to the PC in its turn.
        streamHasKeyboard = true
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["copied in Safari"])
    }

    /// The same when the Mac's newer copy is the text that crossed last: the
    /// PC holds something else now, so the copy still goes.
    func testAMacCopyThatBeatsAnAnswerGoesEvenWhenItCrossedBefore() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("x")
        bridge.syncNow()
        fake.answerWrite(sequence: 10)
        settle()

        bridge.syncNow()
        copyOnTheMac("x")
        fake.answerRead(text: "y", sequence: 11)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "x")

        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["x", "x"])
    }

    // MARK: - The same text again

    /// What both clipboards held is forgotten once the PC holds a password:
    /// the same text copied again on the Mac goes, or ⌘V in the stream would
    /// paste the password.
    func testTheSameTextCopiedAgainGoesAfterAPasswordOnThePC() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("ssh deploy@example")
        bridge.syncNow()
        fake.answerWrite(sequence: 10)
        settle()

        bridge.syncNow()
        fake.answerRead(sequence: 11, isPrivate: true)
        settle()

        copyOnTheMac("ssh deploy@example")
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["ssh deploy@example", "ssh deploy@example"])
    }

    /// The same for an image copied on the PC, which arrives as no text.
    func testTheSameTextCopiedAgainGoesAfterAnImageOnThePC() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("ssh deploy@example")
        bridge.syncNow()
        fake.answerWrite(sequence: 10)
        settle()

        bridge.syncNow()
        fake.answerRead(text: "", sequence: 11)
        settle()

        copyOnTheMac("ssh deploy@example")
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["ssh deploy@example", "ssh deploy@example"])
    }

    /// The other way round: a password copied on the Mac, then the PC copies
    /// what it had sent before. That is the newer copy, and ⌘V on the Mac
    /// gets it rather than the password.
    func testThePCsCopyReplacesAMacPasswordEvenWhenItCrossedBefore() {
        bridge.start(resuming: false)
        bridge.syncNow()
        fake.answerRead(text: "make deploy", sequence: 2)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "make deploy")

        copyAPasswordOnTheMac("hunter2")
        bridge.syncNow()
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, 2)
        fake.answerRead(text: "make deploy", sequence: 3)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "make deploy")
    }

    /// The same once the Mac holds an image: the PC copying the text that
    /// crossed last brings it back, or ⌘V on the Mac would paste the image.
    func testThePCsCopyReplacesAnImageOnTheMacEvenWhenItCrossedBefore() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("make deploy")
        bridge.syncNow()
        fake.answerWrite(sequence: 10)
        settle()

        copyAnImageOnTheMac()
        bridge.syncNow()
        XCTAssertEqual(fake.imageWrites.count, 1, "the picture goes to the PC as a picture")
        fake.answerImageWrite(sequence: 11)
        settle()

        bridge.syncNow()
        fake.answerRead(text: "make deploy", sequence: 12)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "make deploy")
        XCTAssertEqual(fake.writes, ["make deploy"], "the image was sent as text")
    }

    // MARK: - Pictures

    /// A real PNG, small: what the Mac's own screenshots are.
    private func png(_ side: Int = 4) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                   isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    /// A blank greyscale PNG of `width` x `height`: a byte a pixel to build,
    /// and next to nothing once compressed.
    private func blankPNG(width: Int, height: Int) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                   bitsPerSample: 8, samplesPerPixel: 1, hasAlpha: false,
                                   isPlanar: false, colorSpaceName: .deviceWhite,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    /// The Mac sends no bigger a picture than the PC reads, and says so.
    func testAPictureTooLargeForThePCIsNotSentAndIsSaid() {
        XCTAssertEqual(ClipboardBridge.maxPicturePixels, 7680 * 4320, "the host's limit")
        var told = 0
        bridge.onPictureTooLarge = { told += 1 }
        bridge.start(resuming: false)
        streamHasKeyboard = true
        let huge = blankPNG(width: 8000, height: 5000)
        XCTAssertEqual(ClipboardBridge.pixelCount(of: huge), 40_000_000)
        pasteboard.clearContents()
        pasteboard.setData(huge, forType: .png)
        bridge.syncNow()
        XCTAssertTrue(fake.imageWrites.isEmpty)
        XCTAssertEqual(told, 1)
        settle()
        // Once per copy, not at every tick.
        fake.answerRead(sequence: 1, unchanged: true)
        settle()
        bridge.syncNow()
        XCTAssertEqual(told, 1)
    }

    func testAMacPictureGoesToThePCOnceAsPNG() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        let picture = png()
        pasteboard.clearContents()
        pasteboard.setData(picture, forType: .png)
        bridge.syncNow()
        XCTAssertEqual(fake.imageWrites, [picture])
        fake.answerImageWrite(sequence: 3)
        settle()

        // Copied again unchanged: the same picture, which the PC holds.
        pasteboard.clearContents()
        pasteboard.setData(picture, forType: .png)
        bridge.syncNow()
        XCTAssertEqual(fake.imageWrites.count, 1, "the same picture went twice")
        fake.answerRead(sequence: 3, unchanged: true)
        settle()
    }

    /// The host gives a write the number its clipboard had while still open,
    /// and the number moves as it closes: the next read reports the picture
    /// just sent as a change. Fetched, it came back encoded again, and
    /// replaced the Mac's copy with that PNG alone.
    func testAPictureJustSentIsNotBroughtBack() {
        let flavour = NSPasteboard.PasteboardType("com.example.drawing")
        bridge.start(resuming: false)
        streamHasKeyboard = true
        let picture = png()
        pasteboard.clearContents()
        pasteboard.setData(picture, forType: .png)
        pasteboard.setData(Data([1, 2, 3]), forType: flavour)
        let copied = pasteboard.changeCount
        bridge.syncNow()
        XCTAssertEqual(fake.imageWrites, [picture])
        fake.answerImageWrite(sequence: 4)
        settle()

        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, 4)
        fake.answerRead(sequence: 5, hasImage: true)
        settle()
        XCTAssertEqual(fake.imageReads, [], "the picture just sent was fetched back")
        XCTAssertEqual(pasteboard.changeCount, copied)
        XCTAssertEqual(pasteboard.data(forType: flavour), Data([1, 2, 3]))

        // The number that answer gave is the baseline now.
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, 5)
        fake.answerRead(sequence: 5, unchanged: true)
        settle()
        settle()   // it is asked for its mark, to be known by later

        // Copied again unchanged, it does not go again: the PC holds it.
        pasteboard.clearContents()
        pasteboard.setData(picture, forType: .png)
        bridge.syncNow()
        XCTAssertEqual(fake.imageWrites.count, 1, "the same picture went twice")
        fake.answerRead(sequence: 5, unchanged: true)
        settle()

        // A picture copied on the PC after that is a real one, and comes.
        bridge.syncNow()
        fake.answerRead(sequence: 6, hasImage: true)
        settle()
        XCTAssertEqual(fake.imageReads, [6])
        let theirs = png(8)
        fake.answerImageRead(theirs)
        settle()
        XCTAssertEqual(pasteboard.data(forType: .png), theirs)
    }

    /// Only the first answer after the picture went can be its echo: once the
    /// host has said its clipboard is as the write left it, a picture
    /// reported later was copied there.
    func testAPCPictureCopiedAfterOneWasSentStillComes() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        pasteboard.clearContents()
        pasteboard.setData(png(), forType: .png)
        bridge.syncNow()
        fake.answerImageWrite(sequence: 4)
        settle()
        bridge.syncNow()
        fake.answerRead(sequence: 4, unchanged: true)
        settle()
        settle()   // it is asked for its mark, to be known by later

        bridge.syncNow()
        fake.answerRead(sequence: 5, hasImage: true)
        settle()
        XCTAssertEqual(fake.imageReads, [5])
        let theirs = png(8)
        fake.answerImageRead(theirs)
        settle()
        XCTAssertEqual(pasteboard.data(forType: .png), theirs)
    }

    /// Text the PC reports straight after a picture went is no echo of it.
    func testTextCopiedOnThePCAfterAPictureWasSentStillComes() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        pasteboard.clearContents()
        pasteboard.setData(png(), forType: .png)
        bridge.syncNow()
        fake.answerImageWrite(sequence: 4)
        settle()
        bridge.syncNow()
        fake.answerRead(text: "copied on the PC", sequence: 5)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "copied on the PC")
    }

    /// A screenshot copied by an application that offers only TIFF.
    func testATiffOnlyPictureIsSentAsPNG() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        let tiff = NSImage(data: png())!.tiffRepresentation!
        pasteboard.clearContents()
        pasteboard.setData(tiff, forType: .tiff)
        bridge.syncNow()
        waitUntil("the picture went") { self.fake.imageWrites.count == 1 }
        XCTAssertEqual(fake.imageWrites.first?.prefix(4), Data([0x89, 0x50, 0x4E, 0x47]))
    }

    /// Safari's Copy Image: the picture, and its address as a link and as
    /// text. The PC gets the picture; it used to get the address.
    func testAPictureWithItsAddressIsSentAsThePicture() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        pasteboard.clearContents()
        pasteboard.setData(NSImage(data: png())!.tiffRepresentation!, forType: .tiff)
        pasteboard.setString("https://example.com/a%20cat.png", forType: .URL)
        pasteboard.setString("https://example.com/a%20cat.png", forType: .string)
        bridge.syncNow()
        waitUntil("the picture went") { self.fake.imageWrites.count == 1 }
        XCTAssertEqual(fake.writes, [])
    }

    /// When the picture cannot go, the address does, as it always did: one
    /// that is no picture after all, one too big, and one the PC will not
    /// take, after it was tried twice.
    func testTheAddressGoesWhenThePictureCannot() {
        let address = "https://example.com/cat.png"
        func copy(_ data: Data, as type: NSPasteboard.PasteboardType) {
            pasteboard.clearContents()
            pasteboard.setData(data, forType: type)
            pasteboard.setString(address, forType: .URL)
            pasteboard.setString(address, forType: .string)
        }
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copy(blankPNG(width: 8000, height: 5000), as: .png)
        bridge.syncNow()
        XCTAssertEqual(fake.writes, [address])
        XCTAssertTrue(fake.imageWrites.isEmpty)
        fake.answerWrite(sequence: 3)
        settle()

        // Something else between: the same text twice running goes once.
        copyOnTheMac("other")
        bridge.syncNow()
        fake.answerWrite(sequence: 4)
        settle()
        copy(Data([1, 2, 3]), as: .tiff)
        bridge.syncNow()
        waitUntil("the address went") { self.fake.writes.count == 3 }
        XCTAssertEqual(fake.writes.last, address)
        fake.answerWrite(sequence: 5)
        settle()

        copyOnTheMac("other")
        bridge.syncNow()
        fake.answerWrite(sequence: 6)
        settle()
        copy(png(), as: .png)
        bridge.syncNow()
        for sent in 1...2 {
            waitUntil("the picture went \(sent)") { self.syncNowWithNothingNewer(); return self.fake.imageWrites.count == sent }
            fake.answerImageWrite(sequence: nil)
            settle()
        }
        waitUntil("the address went") { self.bridge.syncNow(); return self.fake.writes.count == 5 }
        XCTAssertEqual(fake.writes.last, address)
        XCTAssertEqual(fake.imageWrites.count, 2)
    }

    func testWhatCountsAsAPicturesAddress() {
        func isPicture(_ text: String?, link: String? = nil, picture: Bool = true) -> Bool {
            pasteboard.clearContents()
            if picture { pasteboard.setData(png(), forType: .png) }
            if let link { pasteboard.setString(link, forType: .URL) }
            if let text { pasteboard.setString(text, forType: .string) }
            return ClipboardBridge.isPictureWithItsAddress(pasteboard)
        }
        XCTAssertTrue(isPicture("https://example.com/cat.png", link: "https://example.com/cat.png"))
        XCTAssertTrue(isPicture("https://example.com/né.png", link: "https://example.com/n%C3%A9.png"))
        XCTAssertTrue(isPicture("data:image/png;base64,AAAA", link: "data:image/png;base64,AAAA"))
        // No link: an address in a spreadsheet's cell, with a picture of it.
        XCTAssertFalse(isPicture("https://example.com/cat.png"))
        pasteboard.clearContents()
        pasteboard.setData(png(), forType: .png)
        for type in [NSPasteboard.PasteboardType.URL, .string, .tabularText] {
            pasteboard.setString("https://example.com/", forType: type)
        }
        XCTAssertFalse(ClipboardBridge.isPictureWithItsAddress(pasteboard))
        // Words, with or without an address among them, are a selection.
        XCTAssertFalse(isPicture("A cat: https://example.com/cat.png"))
        XCTAssertFalse(isPicture("cat"))
        XCTAssertFalse(isPicture("Note:this"))
        XCTAssertFalse(isPicture(nil), "a picture alone needs no exception")
        // A link without a picture is a link.
        XCTAssertFalse(isPicture("https://example.com/", link: "https://example.com/", picture: false))
    }

    /// Turn the main run loop until `condition` holds: the encode of a TIFF
    /// is off the main thread and answers on it.
    private func waitUntil(_ what: String, _ condition: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(5)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertTrue(condition(), "waited in vain: \(what)", file: file, line: line)
    }

    private func copyATiffOnTheMac() {
        pasteboard.clearContents()
        pasteboard.setData(NSImage(data: png())!.tiffRepresentation!, forType: .tiff)
    }

    /// Making the PNG of a photo takes a third of a second and more, and it
    /// was done on the main thread as the stream took the keyboard.
    func testATiffIsEncodedOffTheMainThread() {
        var onMain: Bool?
        let lock = NSLock()
        bridge.encodesTIFF = { tiff, tooLarge in
            lock.lock()
            onMain = Thread.isMainThread
            lock.unlock()
            return ClipboardBridge.png(fromTIFF: tiff, tooLarge: &tooLarge)
        }
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyATiffOnTheMac()
        bridge.syncNow()
        XCTAssertEqual(fake.reads, [], "the host was asked while a copy was still to go")
        waitUntil("the picture went") { self.fake.imageWrites.count == 1 }
        lock.lock()
        XCTAssertEqual(onMain, false)
        lock.unlock()
        fake.answerImageWrite(sequence: 3)
        settle()

        // Counted as sent: the same picture copied again does not go again,
        // and the host is asked next.
        copyATiffOnTheMac()
        bridge.syncNow()
        waitUntil("the host was asked") { self.fake.reads.count == 1 }
        XCTAssertEqual(fake.imageWrites.count, 1, "the same picture went twice")
        XCTAssertEqual(fake.reads, [3])
    }

    /// Something copied while the PNG was being made is the newer copy: it
    /// goes, and the picture does not.
    func testACopyMadeWhileATiffWasEncodedWins() {
        let started = DispatchSemaphore(value: 0)
        let mayFinish = DispatchSemaphore(value: 0)
        bridge.encodesTIFF = { tiff, tooLarge in
            started.signal()
            mayFinish.wait()
            return ClipboardBridge.png(fromTIFF: tiff, tooLarge: &tooLarge)
        }
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyATiffOnTheMac()
        bridge.syncNow()
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        copyOnTheMac("copied while the picture was encoded")
        bridge.syncNow()
        mayFinish.signal()
        waitUntil("the newer copy went") { self.fake.writes.count == 1 }
        XCTAssertEqual(fake.writes, ["copied while the picture was encoded"])
        XCTAssertEqual(fake.imageWrites, [])
    }

    /// A bridge stopped while the PNG was being made has not sent the
    /// picture, so the next one does.
    func testATiffStillBeingEncodedAtAStopGoesUnderTheNextBridge() {
        let started = DispatchSemaphore(value: 0)
        let mayFinish = DispatchSemaphore(value: 0)
        bridge.encodesTIFF = { tiff, tooLarge in
            started.signal()
            mayFinish.wait()
            return ClipboardBridge.png(fromTIFF: tiff, tooLarge: &tooLarge)
        }
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyATiffOnTheMac()
        bridge.syncNow()
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        bridge.stop()
        mayFinish.signal()
        settle()
        XCTAssertEqual(fake.imageWrites, [])

        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        bridge.syncNow()
        waitUntil("the picture went") { self.fake.imageWrites.count == 1 }
    }

    /// A TIFF too big to send is said, as a PNG is, once the header is read.
    func testATiffTooLargeForThePCIsSaid() {
        var told = 0
        bridge.onPictureTooLarge = { told += 1 }
        bridge.encodesTIFF = { _, tooLarge in
            tooLarge = true
            return nil
        }
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyATiffOnTheMac()
        bridge.syncNow()
        waitUntil("it was said") { told == 1 }
        XCTAssertEqual(fake.imageWrites, [])
        // And the host is asked, as after any copy that does not go.
        waitUntil("the host was asked") { self.fake.reads.count == 1 }
        fake.answerRead(sequence: 1, unchanged: true)
        settle()
        bridge.syncNow()
        XCTAssertEqual(told, 1)
    }

    /// Finder puts a copied file's icon beside it; the icon is not the copy.
    func testACopyOfFilesSendsNoPicture() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString("file:///Users/someone/report.pdf", forType: .fileURL)
        item.setData(NSImage(data: png())!.tiffRepresentation!, forType: .tiff)
        pasteboard.writeObjects([item])
        bridge.syncNow()
        XCTAssertEqual(fake.imageWrites, [])
    }

    /// Finder puts the files' names on the clipboard as text too; that text
    /// is not the copy either.
    func testACopyOfFilesSendsNoText() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString("file:///Users/someone/report.pdf", forType: .fileURL)
        item.setString("report.pdf", forType: .string)
        pasteboard.writeObjects([item])
        bridge.syncNow()
        XCTAssertEqual(fake.writes, [])
    }

    /// Files copied in Finder are said once, when the stream has the
    /// keyboard, and again for another copy; nothing is sent either way.
    func testACopyOfFilesIsSaidOnceAndNotSent() {
        var told = 0
        bridge.onFilesCopied = { note in
            XCTAssertEqual(note, ClipboardBridge.filesCopiedNote)
            told += 1
        }
        bridge.start(resuming: false)
        func copyFiles() {
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            item.setString("file:///Users/someone/report.pdf", forType: .fileURL)
            item.setString("report.pdf", forType: .string)
            pasteboard.writeObjects([item])
        }
        copyFiles()
        bridge.syncNow()
        XCTAssertEqual(told, 0, "said while the stream did not have the keyboard")
        streamHasKeyboard = true
        bridge.syncNow()
        bridge.syncNow()
        waitUntil("said") { told > 0 }
        XCTAssertEqual(told, 1)
        // The PC's clipboard was asked for meanwhile; its answers free the
        // next tick, and say nothing new.
        func answerThePC() {
            for _ in 0..<5 where fake.isWaiting {
                fake.answerRead(sequence: 1, unchanged: true)
                settle()
            }
        }
        answerThePC()
        XCTAssertEqual(told, 1, "the same copy was said again")
        copyFiles()
        bridge.syncNow()
        answerThePC()
        waitUntil("the other is said") { told > 1 }
        XCTAssertEqual(told, 2, "another copy of files is another note")
        XCTAssertEqual(fake.writes, [])
        XCTAssertEqual(fake.imageWrites, [])
    }

    /// Files copied before the stream opened -- the bridge's baseline -- are
    /// said too, once, when it first has the keyboard.
    func testFilesCopiedBeforeTheStreamAreSaidOnce() throws {
        bridge.stop()
        bridge.forgetHandledCopies()
        pasteboard.clearContents()
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("solstream-copied-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        pasteboard.writeObjects([folder as NSURL])
        bridge = makeBridge(settleTime: 0)
        var notes: [String] = []
        bridge.onFilesCopied = { notes.append($0) }
        bridge.folderPatience = 3600
        bridge.start(resuming: false)
        bridge.syncNow()
        XCTAssertEqual(notes, [], "said before the stream had the keyboard")
        streamHasKeyboard = true
        bridge.syncNow()
        for _ in 0..<5 where fake.isWaiting {
            fake.answerRead(sequence: 1, unchanged: true)
            settle()
        }
        bridge.syncNow()
        waitUntil("said") { !notes.isEmpty }
        // A folder alone is said as one: a drop refuses it unzipped.
        XCTAssertEqual(notes, [ClipboardBridge.foldersCopiedNote])
        XCTAssertEqual(fake.writes, [])
    }

    /// Whether they are folders is for their disk to say, and it may be asleep:
    /// not waited for on the main thread, nor for long, and said once, with a
    /// stream there to say it in.
    func testADiskThatWaitsHoldsUpNoNoteAndNoStream() {
        enum Meanwhile: CaseIterable { case nothing, copied, dropped, stopped, left, turnedOffAndOn }
        for meanwhile in Meanwhile.allCases {
            bridge.stop()
            fake = FakeHost()
            bridge = makeBridge(settleTime: 0)
            var notes: [String] = []
            bridge.onFilesCopied = { notes.append($0) }
            let disk = DispatchSemaphore(value: 0)
            let asks = XCTestExpectation(description: "asks")
            asks.assertForOverFulfill = false
            bridge.isFolder = { url in
                asks.fulfill()
                XCTAssertFalse(Thread.isMainThread)
                XCTAssertEqual(url.lastPathComponent, "report")
                _ = disk.wait(timeout: .now() + 10)
                disk.signal()
                return true
            }
            bridge.folderPatience = meanwhile == .nothing ? 0.2 : 3600
            streamHasKeyboard = true
            bridge.start(resuming: false)
            pasteboard.clearContents()
            pasteboard.writeObjects([URL(fileURLWithPath: "/Volumes/Gone/report") as NSURL])
            func sync() {
                bridge.syncNow()
                for _ in 0..<5 where !fake.pendingReads.isEmpty {
                    fake.answerRead(sequence: 1, unchanged: true)
                    settle()
                }
            }
            func answer() {
                disk.signal()
                ClipboardBridge.folders.sync {}
                // The answer is on the main queue by now, ahead of this.
                let heard = expectation(description: "heard")
                DispatchQueue.main.async { heard.fulfill() }
                wait(for: [heard], timeout: 10)
            }
            sync()
            // Under load the note can come before the disk is even asked,
            // which then it need not be.
            if meanwhile != .nothing { wait(for: [asks], timeout: 10) }
            switch meanwhile {
            case .nothing:
                waitUntil("said without it") { !notes.isEmpty }
                answer(); sync()
                XCTAssertEqual(notes, [ClipboardBridge.filesCopiedNote])
            case .copied:
                pasteboard.clearContents()
                pasteboard.setString("words", forType: .string)
                answer(); sync()
                XCTAssertEqual(notes, [])
            case .dropped:
                bridge.adopt(remoteSequence: 9)
                answer(); sync()
                XCTAssertEqual(notes, [])
            case .stopped:
                bridge.stop()
                answer()
                XCTAssertEqual(notes, [])
            case .left:
                streamHasKeyboard = false
                answer(); sync()
                XCTAssertEqual(notes, [], "said with nowhere to say it")
                streamHasKeyboard = true
                sync(); sync()
                XCTAssertEqual(notes, [ClipboardBridge.foldersCopiedNote])
            case .turnedOffAndOn:
                bridge.stop()
                streamHasKeyboard = false
                bridge.start(resuming: true)
                answer(); sync()
                XCTAssertEqual(notes, [])
                streamHasKeyboard = true
                sync()
                waitUntil("said after all") { !notes.isEmpty }
                sync()
                XCTAssertEqual(notes, [ClipboardBridge.foldersCopiedNote])
            }
            disk.signal()
        }
    }

    /// Files copied before the stream, and others dropped on it before it had
    /// the keyboard: "⌘V pastes", as the drop says, is what is true now, and
    /// the word that copied files can't be pasted does not go over it.
    func testADropBeforeTheKeyboardEndsTheNoteOnFilesCopiedEarlier() {
        bridge.stop()
        bridge.forgetHandledCopies()
        pasteboard.clearContents()
        pasteboard.writeObjects([URL(fileURLWithPath: "/tmp/report.pdf") as NSURL])
        bridge = makeBridge(settleTime: 0)
        var notes: [String] = []
        bridge.onFilesCopied = { notes.append($0) }
        bridge.isFolder = { _ in false }
        streamHasKeyboard = false
        func sync() {
            bridge.syncNow()
            for _ in 0..<5 where !fake.pendingReads.isEmpty {
                fake.answerRead(sequence: 9, unchanged: true)
                settle()
            }
            ClipboardBridge.folders.sync {}
            let heard = expectation(description: "heard")
            DispatchQueue.main.async { heard.fulfill() }
            wait(for: [heard], timeout: 10)
        }
        bridge.start(resuming: false)
        sync()
        bridge.adopt(remoteSequence: 9)
        streamHasKeyboard = true
        sync(); sync()
        XCTAssertEqual(notes, [], "said over the drop's own note")
        // Nor after the sync was off for a moment.
        bridge.stop()
        bridge.start(resuming: true)
        sync(); sync()
        XCTAssertEqual(notes, [])
        // The next copy of files is news again.
        pasteboard.clearContents()
        pasteboard.writeObjects([URL(fileURLWithPath: "/tmp/other.pdf") as NSURL])
        sync(); sync()
        XCTAssertEqual(notes, [ClipboardBridge.filesCopiedNote])
    }

    /// Copy a link, then open the stream or Switch App: a new bridge is built,
    /// and it used to take the link as its baseline and bring the PC's
    /// clipboard over it.
    func testAMacCopyMadeBetweenBridgesGoesToThePCInsteadOfBeingOverwritten() {
        bridge.start(resuming: false)
        bridge.stop()
        copyOnTheMac("https://example.com/link")

        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        bridge.syncNow()
        XCTAssertEqual(fake.reads, [], "the PC's clipboard was asked for over a copy still to send")

        streamHasKeyboard = true
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["https://example.com/link"])
        fake.answerWrite(sequence: 4)
        settle()

        // Asked from the write's own sequence, so what the PC had before is
        // never brought over the link.
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, 4)
        fake.answerRead(sequence: 4, unchanged: true)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "https://example.com/link")

        // And a copy made on the PC after that comes over as usual.
        bridge.syncNow()
        fake.answerRead(text: "copied on the PC later", sequence: 5)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "copied on the PC later")
    }

    /// Copies made while sync was off never cross, even when sync is back on
    /// by the time the next stream opens.
    func testAMacCopyMadeWhileSyncWasOffIsNotSentByTheNextBridge() {
        bridge.forgetHandledCopies()   // built with sync off
        copyOnTheMac("copied while sync was off")

        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        streamHasKeyboard = true
        bridge.syncNow()
        XCTAssertEqual(fake.writes, [])
    }

    /// With nothing copied on the Mac since, a new bridge brings the PC's
    /// clipboard over as a first one does.
    func testANewBridgeWithNoMacCopySinceBringsThePCsClipboard() {
        bridge.start(resuming: false)
        bridge.stop()

        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        bridge.syncNow()
        fake.answerRead(text: "copied on the PC", sequence: 9)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "copied on the PC")
    }

    // MARK: - From one bridge to the next

    private func copyFilesOnTheMac() {
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString("file:///Users/someone/report.pdf", forType: .fileURL)
        item.setString("report.pdf", forType: .string)
        pasteboard.writeObjects([item])
    }

    /// The first bridge of these tests: the PC's text has come over at
    /// sequence 3.
    private func bringThePCsTextOver() {
        fake.name = "office-pc"
        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        bridge.syncNow()
        fake.answerRead(text: "old PC text", sequence: 3)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "old PC text")
    }

    /// Files copied on the Mac stay on the Mac. Switch App or Retry builds a
    /// new bridge, whose first read used to be answered in full and written
    /// over them, though the PC had copied nothing.
    func testFilesKeptOnTheMacAreNotOverwrittenByTheNextBridge() {
        bringThePCsTextOver()
        copyFilesOnTheMac()
        streamHasKeyboard = true
        bridge.syncNow()
        XCTAssertEqual(fake.writes, [])
        fake.answerRead(sequence: 3, unchanged: true)
        settle()
        bridge.stop()

        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, 3, "the new bridge asked for the PC's clipboard in full")
        fake.answerRead(sequence: 3, unchanged: true)
        settle()
        XCTAssertEqual(pasteboard.types?.contains(.fileURL), true)

        // What the PC copies after that comes over, as within one bridge.
        bridge.syncNow()
        fake.answerRead(text: "copied on the PC later", sequence: 4)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "copied on the PC later")
    }

    /// The same for a password, which is kept here at the next tick whether
    /// or not the stream has the keyboard.
    func testAPasswordKeptOnTheMacIsNotOverwrittenByTheNextBridge() {
        bringThePCsTextOver()
        copyAPasswordOnTheMac("hunter2")
        bridge.syncNow()
        settle()
        bridge.stop()

        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, 3)
        fake.answerRead(sequence: 3, unchanged: true)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "hunter2")
        XCTAssertEqual(fake.writes, [])
    }

    /// A Mac copy that crossed is still the Mac's own, with every flavour it
    /// had, after the next bridge reads its text back from the PC -- even when
    /// the first was stopped before it learned the number the PC ended on.
    func testACopyThatCrossedKeepsItsFlavoursUnderTheNextBridge() {
        let flavour = NSPasteboard.PasteboardType("com.example.cells")
        fake.name = "office-pc"
        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        streamHasKeyboard = true
        pasteboard.clearContents()
        pasteboard.setString("a\tb", forType: .string)
        pasteboard.setData(Data([1, 2, 3]), forType: flavour)
        let copied = pasteboard.changeCount
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["a\tb"])
        fake.answerWrite(sequence: 4)
        settle()
        bridge.stop()

        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, 4)
        fake.answerRead(text: "a\tb", sequence: 5)
        settle()
        XCTAssertEqual(pasteboard.changeCount, copied, "its own text was written over it")
        XCTAssertEqual(pasteboard.data(forType: flavour), Data([1, 2, 3]))
    }

    /// A picture from the PC, already here, is not fetched again by every
    /// bridge after the one that brought it.
    func testAPCPictureAlreadyHereIsNotFetchedAgainByTheNextBridge() {
        fake.name = "office-pc"
        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        bridge.syncNow()
        fake.answerRead(sequence: 7, hasImage: true)
        settle()
        let picture = png()
        fake.answerImageRead(picture)
        settle()
        let brought = pasteboard.changeCount
        bridge.stop()

        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, 7)
        fake.answerRead(sequence: 7, unchanged: true)
        settle()
        XCTAssertEqual(fake.imageReads, [7])
        XCTAssertEqual(pasteboard.changeCount, brought)
    }

    /// A picture the PC named but that had not come when the bridge was
    /// replaced: the next one asks for the PC's clipboard in full, and
    /// fetches it. Going on from the number that named it, it was told
    /// "unchanged" and the picture never came.
    func testAPCPictureStillOnItsWayAtAStopIsFetchedByTheNextBridge() {
        bringThePCsTextOver()
        bridge.syncNow()
        fake.answerRead(sequence: 7, hasImage: true)
        settle()
        XCTAssertEqual(fake.imageReads, [7])
        bridge.stop()
        fake.answerImageRead(png())
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "old PC text")

        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, .some(nil), "the new bridge went on from the picture's number")
        fake.answerRead(sequence: 7, hasImage: true)
        settle()
        XCTAssertEqual(fake.imageReads, [7, 7])
        let picture = png()
        fake.answerImageRead(picture)
        settle()
        XCTAssertEqual(pasteboard.data(forType: .png), picture)
    }

    /// A picture sent just before the bridge was replaced: the next one
    /// knows the PC's report of it for what it is.
    func testAPictureSentUnderTheLastBridgeIsNotBroughtBackByTheNext() {
        fake.name = "office-pc"
        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        streamHasKeyboard = true
        pasteboard.clearContents()
        pasteboard.setData(png(), forType: .png)
        bridge.syncNow()
        fake.answerImageWrite(sequence: 4)
        settle()
        bridge.stop()

        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, 4)
        fake.answerRead(sequence: 5, hasImage: true)
        settle()
        XCTAssertEqual(fake.imageReads, [])
    }

    /// Another PC's numbers mean nothing here: its clipboard comes over as
    /// a first stream's does.
    func testWhatWasLearnedOfOnePCIsNotUsedForAnother() {
        bringThePCsTextOver()
        bridge.stop()

        fake.name = "den-pc"
        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, .some(nil))
        fake.answerRead(text: "the other PC's text", sequence: 3)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "the other PC's text")
    }

    /// Sync turned off and on again: nothing from before it was off is
    /// passed on, as nothing is within the bridge that was resumed.
    func testNothingIsPassedOnAcrossSyncBeingOff() {
        bringThePCsTextOver()
        bridge.stop()
        bridge.forgetHandledCopies()

        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, .some(nil))
        fake.answerRead(text: "copied on the PC", sequence: 9)
        settle()

        // And a bridge resumed mid-stream passes on only what it sees after.
        bridge.stop()
        bridge.start(resuming: true)
        bridge.stop()
        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, .some(nil))
    }

    func testAPCPictureComesToTheMac() {
        bridge.start(resuming: false)
        bridge.syncNow()
        fake.answerRead(sequence: 7, hasImage: true)
        settle()
        XCTAssertEqual(fake.imageReads, [7])
        let picture = png()
        fake.answerImageRead(picture)
        settle()
        XCTAssertEqual(pasteboard.data(forType: .png), picture)
        XCTAssertNotNil(pasteboard.data(forType: .tiff),
                        "macOS offers the PNG as TIFF, for what reads only that")

        // Not sent back: it is the PC's own.
        streamHasKeyboard = true
        bridge.syncNow()
        XCTAssertEqual(fake.imageWrites, [])
    }

    /// Copied on the Mac while the PC's picture was on its way: the Mac's
    /// copy is newer, and stays.
    func testAMacCopyMadeWhileAPCPictureWasFetchedIsKept() {
        bridge.start(resuming: false)
        bridge.syncNow()
        fake.answerRead(sequence: 7, hasImage: true)
        settle()
        copyOnTheMac("newer")
        fake.answerImageRead(png())
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "newer")
        XCTAssertNil(pasteboard.data(forType: .png))
    }

    /// Files dropped on a window are on the PC's clipboard; a Mac copy made
    /// before the drop, still held, must not go over them when the window
    /// takes the keyboard.
    func testFilesPutOnThePCAreNotReplacedByAHeldMacCopy() {
        bridge.start(resuming: false)
        copyOnTheMac("https://example.com")
        bridge.adopt(remoteSequence: 40)
        streamHasKeyboard = true
        bridge.syncNow()
        XCTAssertEqual(fake.writes, [], "the held copy went over the files")
        XCTAssertEqual(fake.reads, [40])
    }

    /// A picture that failed to come is asked for once more, and not again.
    func testAPCPictureThatFailedIsAskedForOnceMore() {
        bridge.start(resuming: false)
        bridge.syncNow()
        fake.answerRead(sequence: 7, hasImage: true)
        settle()
        fake.answerImageRead(nil)
        settle()
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last ?? -1, nil, "asked as new, so the picture is named again")
        fake.answerRead(sequence: 7, hasImage: true)
        settle()
        fake.answerImageRead(nil)
        settle()
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, 7, "a picture the host cannot send is not asked for again")
    }

    /// The same picture copied again after something that did not cross is a
    /// copy worth sending: the PC no longer holds it.
    func testTheSamePictureAfterAPrivateCopyOnThePCGoesAgain() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        let picture = png()
        pasteboard.clearContents()
        pasteboard.setData(picture, forType: .png)
        bridge.syncNow()
        fake.answerImageWrite(sequence: 3)
        settle()
        bridge.syncNow()
        fake.answerRead(sequence: 4, isPrivate: true)
        settle()
        pasteboard.clearContents()
        pasteboard.setData(picture, forType: .png)
        bridge.syncNow()
        XCTAssertEqual(fake.imageWrites.count, 2)
    }

    /// A picture the host could not send leaves the Mac's clipboard alone.
    func testAPCPictureThatDoesNotComeChangesNothing() {
        copyOnTheMac("kept")
        bridge.start(resuming: true)
        bridge.syncNow()
        fake.answerRead(sequence: 1)
        settle()
        bridge.syncNow()
        fake.answerRead(sequence: 2, hasImage: true)
        settle()
        fake.answerImageRead(nil)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "kept")
    }

    /// And once the Mac's clipboard has been emptied, here after a copy that
    /// came from the PC.
    func testThePCsCopyReplacesAnEmptiedMacClipboardEvenWhenItCrossedBefore() {
        bridge.start(resuming: false)
        bridge.syncNow()
        fake.answerRead(text: "make deploy", sequence: 2)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "make deploy")

        pasteboard.clearContents()
        pasteboard.setString("", forType: .string)
        streamHasKeyboard = true
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, 2)
        fake.answerRead(text: "make deploy", sequence: 3)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "make deploy")
        XCTAssertEqual(fake.writes, [], "the empty clipboard was sent")
    }

    /// A copy the host did not take — another program held the PC's
    /// clipboard open — is not on the PC, so copying it again sends it again.
    func testTheSameTextCopiedAgainGoesAfterTheHostDidNotTakeIt() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("ssh deploy@example")
        bridge.syncNow()
        fake.answerWrite(sequence: nil)
        settle()

        copyOnTheMac("ssh deploy@example")
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["ssh deploy@example", "ssh deploy@example"])
    }

    /// A copy the host did not take goes once more by itself, without being
    /// copied again -- and only once: one the PC cannot take at all is not
    /// sent every second.
    func testACopyTheHostDidNotTakeIsSentOnceMore() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("ssh deploy@example")
        bridge.syncNow()
        fake.answerWrite(sequence: nil)
        settle()

        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["ssh deploy@example", "ssh deploy@example"])
        fake.answerWrite(sequence: nil)
        settle()

        bridge.syncNow()
        XCTAssertEqual(fake.writes.count, 2, "sent a third time")
    }

    func testAPictureTheHostDidNotTakeIsSentOnceMore() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        let picture = png()
        pasteboard.clearContents()
        pasteboard.setData(picture, forType: .png)
        bridge.syncNow()
        fake.answerImageWrite(sequence: nil)
        settle()

        bridge.syncNow()
        XCTAssertEqual(fake.imageWrites, [picture, picture])
        fake.answerImageWrite(sequence: nil)
        settle()

        bridge.syncNow()
        XCTAssertEqual(fake.imageWrites.count, 2, "sent a third time")
    }

    /// The PC was away for both tries: the copy goes once it is back.
    private func failTwice(_ text: String) {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac(text)
        for _ in 0..<2 {
            bridge.syncNow()
            fake.answerWrite(sequence: nil)
            settle()
        }
        XCTAssertEqual(fake.writes, [text, text])
    }

    /// With nothing asking it to: the PC is read again and again.
    func testARunningBridgeLooksByItself() {
        bridge = makeBridge(settleTime: 0, polls: true)
        bridge.start(resuming: false)
        let first = fake.reads.count
        for look in 1...2 {
            waitUntil("look \(look)") { self.fake.reads.count >= first + look }
            fake.answerRead(sequence: 1, unchanged: true)
            settle()
        }
    }

    func testACopyMadeWhileThePCWasAwayGoesOnceItIsBack() {
        failTwice("made while away")
        bridge.hostCameBack()
        bridge.syncNow()
        XCTAssertEqual(fake.writes.count, 3, "the PC never got the copy")
        fake.answerWrite(sequence: 9)
        settle()

        // It has it now: another drop does not send it again.
        bridge.hostCameBack()
        bridge.syncNow()
        XCTAssertEqual(fake.writes.count, 3, "sent over whatever the PC holds since")
    }

    func testAPictureCopiedWhileThePCWasAwayGoesOnceItIsBack() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        let picture = png()
        pasteboard.clearContents()
        pasteboard.setData(picture, forType: .png)
        for _ in 0..<2 {
            bridge.syncNow()
            fake.answerImageWrite(sequence: nil)
            settle()
        }
        bridge.hostCameBack()
        bridge.syncNow()
        XCTAssertEqual(fake.imageWrites, [picture, picture, picture])
    }

    /// A picture with its address, refused twice. `text` is what it carries
    /// as text beside its link.
    private func refusePicture(text: String) {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        pasteboard.clearContents()
        pasteboard.setData(png(), forType: .png)
        pasteboard.setString(text, forType: .URL)
        pasteboard.setString(text, forType: .string)
        for sent in 1...2 {
            // One tick: another would send what comes after the refusal.
            bridge.syncNow()
            waitUntil("the picture went \(sent)") { self.fake.imageWrites.count == sent }
            fake.answerImageWrite(sequence: nil)
            settle()
        }
    }

    /// The PC is back before the address went in the picture's place: it gets
    /// the picture, which it was only away for.
    func testThePictureGoesWhenThePCIsBackBeforeItsAddressWent() {
        refusePicture(text: "https://example.com/cat.png")
        bridge.hostCameBack()
        waitUntil("the picture went") { self.bridge.syncNow(); return self.fake.imageWrites.count == 3 }
        XCTAssertEqual(fake.writes, [])
    }

    /// Nor was there anybody to take the address: the picture goes then, too.
    func testThePictureGoesOnceThePCIsBackWhenItsAddressFailedToo() {
        refusePicture(text: "https://example.com/cat.png")
        bridge.syncNow()
        XCTAssertEqual(fake.writes.count, 1)
        fake.answerWrite(sequence: nil)
        settle()
        bridge.hostCameBack()
        waitUntil("the picture went") { self.bridge.syncNow(); return self.fake.imageWrites.count == 3 }
        XCTAssertEqual(fake.writes.count, 1)
    }

    /// The PC took the address: the picture does not go over what it has
    /// copied since.
    func testThePictureDoesNotFollowAnAddressThePCTook() {
        refusePicture(text: "https://example.com/cat.png")
        waitUntil("the address went") { self.bridge.syncNow(); return self.fake.writes.count == 1 }
        fake.answerWrite(sequence: 9)
        settle()
        bridge.hostCameBack()
        bridge.syncNow()
        settle()
        bridge.syncNow()
        XCTAssertEqual(fake.imageWrites.count, 2)
        XCTAssertEqual(fake.writes.count, 1)
    }

    /// A picture written out as its own address is no use as text.
    func testAPictureWrittenOutAsItsAddressIsNotSentAsText() {
        refusePicture(text: "data:image/png;base64,iVBORw0KGgo=")
        bridge.syncNow()
        settle()
        bridge.syncNow()
        XCTAssertEqual(fake.writes, [])
    }

    /// A copy that crossed before the drop is not sent again after it: the PC
    /// may have copied something since.
    func testACopyThatCrossedIsNotSentAgainWhenThePCIsBack() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("crossed")
        bridge.syncNow()
        fake.answerWrite(sequence: 3)
        settle()
        bridge.hostCameBack()
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["crossed"])
    }

    /// Files put on the PC's clipboard after the copy failed stay there.
    func testACopyThePCMissedDoesNotGoOverFilesDroppedSince() {
        failTwice("before the files")
        bridge.adopt(remoteSequence: 40)
        bridge.hostCameBack()
        bridge.syncNow()
        XCTAssertEqual(fake.writes.count, 2, "the copy went over the files")
    }

    /// Nor does one whose failure is only heard after the files went.
    func testACopyFailingAfterTheFilesWentDoesNotGoOverThem() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("before the files")
        bridge.syncNow()
        bridge.adopt(remoteSequence: 40)
        fake.answerWrite(sequence: nil)
        settle()
        bridge.hostCameBack()
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["before the files"])
    }

    /// Sync turned off and on leaves what was copied before where it was.
    func testACopyThePCMissedDoesNotGoAfterSyncWasTurnedOff() {
        failTwice("before it was off")
        bridge.stop()
        bridge.start(resuming: true)
        bridge.hostCameBack()
        bridge.syncNow()
        XCTAssertEqual(fake.writes.count, 2)
    }

    /// A new copy made before the retry goes instead; the failed one is not
    /// sent over it.
    func testANewCopyWinsOverARetry() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("first")
        bridge.syncNow()
        fake.answerWrite(sequence: nil)
        copyOnTheMac("second")
        settle()

        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["first", "second"])
    }

    /// Sync turned off while a write was on its way: its failure afterwards
    /// sends nothing, and stops nothing being forgotten.
    func testAFailureAfterStopSendsNothing() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("on its way")
        bridge.syncNow()
        bridge.stop()
        fake.answerWrite(sequence: nil)
        settle()
        XCTAssertEqual(fake.writes, ["on its way"])
    }

    /// Turned on mid-stream, sync starts from nothing having crossed: either
    /// side may have copied anything while it was off.
    func testTurningSyncBackOnForgetsWhatCrossedBefore() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("ssh deploy@example")
        bridge.syncNow()
        fake.answerWrite(sequence: 10)
        settle()
        bridge.stop()

        bridge.start(resuming: true)
        bridge.syncNow()
        fake.answerRead(text: "copied on the PC while sync was off", sequence: 14)
        settle()

        copyOnTheMac("ssh deploy@example")
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["ssh deploy@example", "ssh deploy@example"])
    }

    // MARK: - Pace

    /// A sync asked for while a question is on the wire is not dropped: it
    /// goes as soon as the answer is in, ahead of the next tick.
    func testASyncAskedForMidRequestGoesWhenTheAnswerIsIn() {
        bridge.start(resuming: false)
        bridge.syncNow()
        XCTAssertEqual(fake.reads.count, 1)

        copyOnTheMac("copied while asking")
        streamHasKeyboard = true
        bridge.syncNow()
        XCTAssertEqual(fake.writes, [], "a second request went out over the first")

        fake.answerRead(sequence: 3, unchanged: true)
        settle()
        XCTAssertEqual(fake.writes, ["copied while asking"])
    }

    func testTheHostIsAskedBrisklyWhileTheStreamHasTheKeyboard() {
        bridge.start(resuming: false)
        XCTAssertEqual(bridge.pollInterval, ClipboardBridge.idleInterval)

        streamHasKeyboard = true
        bridge.syncNow()
        XCTAssertEqual(bridge.pollInterval, ClipboardBridge.briskInterval)
    }

    /// A host that could not answer is left alone for a while, but a change
    /// of keyboard still asks it straight away: a paste is about to depend on
    /// the answer.
    func testAChangeOfKeyboardAsksAgainEvenAfterAFailedRead() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        bridge.syncNow()
        fake.failRead()
        settle()
        let asked = fake.reads.count

        streamHasKeyboard = false
        bridge.syncNow()
        XCTAssertEqual(fake.reads.count, asked + 1)
    }

    /// Nor is a change of keyboard that came while a read was on the wire
    /// held back when that read fails: it asks again the moment it can.
    func testAChangeOfKeyboardQueuedBehindAFailedReadStillAsks() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        bridge.syncNow()
        XCTAssertEqual(fake.reads.count, 1)

        streamHasKeyboard = false
        bridge.syncNow()
        fake.failRead()
        settle()
        XCTAssertEqual(fake.reads.count, 2)
    }

    func testAStoppedBridgeAsksNothing() {
        bridge.start(resuming: false)
        bridge.stop()
        streamHasKeyboard = true
        copyOnTheMac("after the stop")
        bridge.syncNow()
        XCTAssertEqual(fake.reads, [])
        XCTAssertEqual(fake.writes, [])
        XCTAssertNil(bridge.pollInterval)
    }

    // MARK: - A copy the PC never took

    /// The next stream's bridge to the same PC, after the last was stopped.
    private func nextBridge() {
        bridge.stop()
        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
    }

    private func bridgeToANamedPC() {
        fake.name = "office-pc"
        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        streamHasKeyboard = true
    }

    /// Copied while the connection was down, then Back to Apps and the app
    /// opened again: it crosses, and the PC's clipboard is not brought over it.
    func testACopyThePCNeverTookIsLeftToTheNextStream() {
        bridgeToANamedPC()
        bridge.syncNow()
        fake.answerRead(text: "old", sequence: 40)
        settle()
        copyOnTheMac("made while away")
        for _ in 0..<2 {
            syncNowWithNothingNewer()
            fake.answerWrite(sequence: nil)
            settle()
        }
        nextBridge()
        syncNowWithNothingNewer()
        XCTAssertEqual(fake.writes, Array(repeating: "made while away", count: 3))
        XCTAssertEqual(pasteboard.string(forType: .string), "made while away")
    }

    func testACopyOnItsWayAtTheEndIsSentAgainUnlessItWasTaken() {
        for taken in [false, true] {
            bridgeToANamedPC()
            fake.writes = []
            copyOnTheMac("on its way \(taken)")
            bridge.syncNow()
            // As the app lets go of it: the answer finds no bridge.
            bridge.stop()
            bridge = nil
            fake.answerWrite(sequence: taken ? 50 : nil)
            settle()
            bridge = makeBridge(settleTime: 0)
            bridge.start(resuming: false)
            bridge.syncNow()
            XCTAssertEqual(fake.writes.count, taken ? 1 : 2, "taken: \(taken)")
            if taken { fake.answerRead(text: "", sequence: 50, unchanged: true) }
            else { fake.answerWrite(sequence: 51) }
            settle()
            bridge.stop()
        }
    }

    /// A copy a PC missed waits for word of whether anything was copied there
    /// since; nothing was.
    private func syncNowWithNothingNewer() {
        bridge.syncNow()
        guard !fake.pendingReads.isEmpty else { return }
        fake.answerRead(text: "", sequence: fake.reads.last.flatMap { $0 } ?? 0, unchanged: true)
        settle()
    }

    private func refuseTwice(_ text: String) {
        copyOnTheMac(text)
        for _ in 0..<2 {
            syncNowWithNothingNewer()
            fake.answerWrite(sequence: nil)
            settle()
        }
    }

    /// Refused by one PC, a copy is not sent to another, nor replaced by what
    /// that one has: it is still the first one's. Also when it was about to
    /// go again, after one refusal or once its PC was back.
    func testACopyForOnePCIsNotSentToAnother() {
        for (refusals, cameBack) in [(1, false), (2, false), (2, true)] {
            let text = "for the office \(refusals) \(cameBack)"
            bridgeToANamedPC()
            fake.writes = []
            copyOnTheMac(text)
            for _ in 0..<refusals {
                syncNowWithNothingNewer()
                fake.answerWrite(sequence: nil)
                settle()
            }
            if cameBack { bridge.hostCameBack() }
            bridge.stop()
            fake.name = "home-pc"
            bridge = makeBridge(settleTime: 0)
            bridge.start(resuming: false)
            bridge.syncNow()
            XCTAssertEqual(fake.writes.count, refusals, text)
            fake.answerRead(text: "at home all along", sequence: 7)
            settle()
            XCTAssertEqual(pasteboard.string(forType: .string), text)
            bridge.syncNow()
            fake.answerRead(text: "", sequence: 7, unchanged: true)
            settle()
            bridge.stop()
            bridgeToANamedPC()
            syncNowWithNothingNewer()
            XCTAssertEqual(fake.writes, Array(repeating: text, count: refusals + 1))
            fake.answerWrite(sequence: 9)
            settle()
            bridge.stop()
        }
    }

    /// The bridge to a PC by that name, in place of the one there is.
    private func bridge(to name: String) {
        bridge.stop()
        fake.name = name
        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
    }

    /// Opened again and closed before the copy went, the PC that refused it is
    /// still the only one it is for.
    func testARefusedCopyIsStillThatPCsAfterAStreamThatNeverSentIt() {
        bridgeToANamedPC()
        let office = fake.name!
        refuseTwice("for the office")
        streamHasKeyboard = false
        bridge(to: office)
        bridge(to: "home-pc")
        streamHasKeyboard = true
        bridge.syncNow()
        XCTAssertEqual(fake.writes.count, 2, "sent to the PC at home")
        fake.answerRead(text: "at home", sequence: 7)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "for the office")
    }

    /// What is copied on the other PC meanwhile comes, though between two
    /// streams: its clipboard was only the baseline the first time.
    func testACopyOnTheOtherPCBetweenItsStreamsComes() {
        bridgeToANamedPC()
        refuseTwice("for the office")
        bridge(to: "home-pc")
        bridge.syncNow()
        fake.answerRead(text: "at home all along", sequence: 7)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "for the office")
        bridge(to: "home-pc")
        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, 7)
        fake.answerRead(text: "copied at home since", sequence: 8)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "copied at home since")
    }

    /// The PC that refused it, at another of its addresses, is not another PC.
    func testACopyFollowsItsPCToAnotherAddress() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("solstream-clip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let names = TokenStore.namesDefaults
        TokenStore.directoryOverride = folder
        TokenStore.namesDefaults = try XCTUnwrap(
            UserDefaults(suiteName: folder.appendingPathComponent("names").path))
        defer {
            TokenStore.directoryOverride = nil
            TokenStore.namesDefaults = names
            try? FileManager.default.removeItem(at: folder)
        }
        for (address, name, token) in [("192.0.2.10", "OFFICE", "aa"), ("100.64.0.9", "OFFICE", "aa"),
                                       ("192.0.2.20", "OFFICE", "bb")] {
            TokenStore.set(token, for: address)
            TokenStore.setName(name, for: address)
        }
        bridge(to: "192.0.2.10")
        streamHasKeyboard = true
        refuseTwice("for the office")
        // A PC by the same name and with another token is another.
        bridge(to: "192.0.2.20")
        bridge.syncNow()
        XCTAssertEqual(fake.writes.count, 2)
        fake.answerRead(text: "", sequence: 1)
        settle()
        bridge(to: "100.64.0.9")
        bridge.syncNow()
        XCTAssertEqual(fake.writes.count, 3)
        fake.answerWrite(sequence: 2)
        settle()
    }

    /// Back while the copy is on its way to it: taken, it does not go again.
    func testACopyTakenAsThePCComesBackGoesOnce() {
        bridgeToANamedPC()
        copyOnTheMac("once")
        bridge.syncNow()
        fake.answerWrite(sequence: nil)
        settle()
        syncNowWithNothingNewer()
        bridge.hostCameBack()
        fake.answerWrite(sequence: 5)
        settle()
        bridge(to: "home-pc")
        bridge.syncNow()
        XCTAssertEqual(fake.writes.count, 2)
        fake.answerRead(text: "", sequence: 7)
        settle()
        // Refused on its way instead, it still gets its other try.
        bridgeToANamedPC()
        fake.writes = []
        refuseTwice("twice")
        bridge.hostCameBack()
        syncNowWithNothingNewer()
        bridge.hostCameBack()
        fake.answerWrite(sequence: nil)
        settle()
        syncNowWithNothingNewer()
        XCTAssertEqual(fake.writes.count, 4)
        fake.answerWrite(sequence: 9)
        settle()
    }

    func testTheCopyOnItsWayIsTheOneLeft() {
        bridgeToANamedPC()
        refuseTwice("first")
        copyOnTheMac("second")
        bridge.syncNow()
        nextBridge()
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["first", "first", "second", "second"])
    }

    /// Refused, and then something that does not cross is copied on the PC, or
    /// files from the Mac are put there: the old copy does not go over it.
    func testARefusedCopyDoesNotGoOverSomethingNewer() {
        for files in [false, true] {
            bridgeToANamedPC()
            fake.writes = []
            bridge.syncNow()
            fake.answerRead(text: "there before \(files)", sequence: files ? 46 : 40)
            settle()
            refuseTwice("refused \(files)")
            if files {
                bridge.adopt(remoteSequence: 47)
            } else {
                bridge.syncNow()
                fake.answerRead(text: "", sequence: 45)
                settle()
            }
            nextBridge()
            bridge.syncNow()
            if fake.isWaiting { fake.answerRead(text: "", sequence: 45, unchanged: true) }
            settle()
            XCTAssertEqual(fake.writes.count, 2, "files: \(files)")
            XCTAssertFalse(fake.isWaiting)
            bridge.stop()
        }
    }

    /// The host left the Mac's picture off, over a picture copied on the PC as
    /// it came: that is fetched, not taken for the Mac's coming back.
    func testAPictureCopiedOnThePCMeanwhileIsFetched() {
        for (answer, fetched) in [(0, [41]), (41, [])] {
            fake.imageReads = []
            bridgeToANamedPC()
            copyAnImageOnTheMac()
            bridge.syncNow()
            fake.answerImageWrite(sequence: answer)
            settle()
            bridge.syncNow()
            fake.answerRead(text: "", sequence: 41, hasImage: true)
            settle()
            XCTAssertEqual(fake.imageReads, fetched)
            if answer == 0 { fake.answerImageRead(nil) }
            settle()
            bridge.stop()
        }
    }

    // MARK: - The same words, copied another way

    private func copyOnTheMac(_ text: String, html: String?) {
        copyOnTheMac(text)
        if let html { pasteboard.setString(html, forType: .html) }
    }

    /// The words alone were compared: a link corrected and copied again, or
    /// the text copied without its formatting, left the PC pasting the old one.
    func testTheSameWordsWithOtherFormattingAreAnotherCopy() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        let copies: [String?] = ["<a href='https://old.example'>List</a>",
                                 "<a href='https://new.example'>List</a>", nil]
        for (index, html) in copies.enumerated() {
            copyOnTheMac("List", html: html)
            bridge.syncNow()
            XCTAssertEqual(fake.writes.count, index + 1, "copy \(index) was not sent")
            fake.answerWrite(sequence: 5 + index)
            settle()
        }
        XCTAssertEqual(fake.richWrites.map { $0.html?.contains("new.example") }.last, true)
        // And once more the same: nothing to send.
        copyOnTheMac("List", html: nil)
        bridge.syncNow()
        XCTAssertEqual(fake.writes.count, copies.count)
    }

    /// What came from the PC, formatting and all, is not sent back to it.
    func testFormattedTextFromThePCIsNotACopyMadeHere() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        bridge.syncNow()
        fake.answerRead(text: "List", sequence: 3,
                        rich: AgentConnection.RichText(html: "<b>List</b>", rtf: nil))
        settle()
        // Copied again just as it is, in this stream or the next.
        let html = pasteboard.string(forType: .html)
        copyOnTheMac("List", html: html)
        bridge.syncNow()
        XCTAssertEqual(fake.writes, [])
    }

    /// The words are the same on both, and the PC's formatting is newer: the
    /// Mac's, copied again, goes.
    func testTheMacsFormattingGoesAgainOverThePCs() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("List", html: "<a href='https://old.example'>List</a>")
        bridge.syncNow()
        fake.answerWrite(sequence: 41)
        settle()
        bridge.syncNow()
        fake.answerRead(text: "List", sequence: 42, rich: AgentConnection.RichText(
            html: "<a href='https://new.example'>List</a>", rtf: nil))
        settle()
        copyOnTheMac("List", html: "<a href='https://old.example'>List</a>")
        bridge.syncNow()
        XCTAssertEqual(fake.writes.count, 2)
    }

    // MARK: - A host that says whose copy it holds

    private func rich(_ html: String) -> AgentConnection.RichText { .init(html: html) }

    /// The next read, answered.
    private func read(_ text: String = "", sequence: Int, hasImage: Bool = false,
                      rich: AgentConnection.RichText = .init(), ours: Bool?) {
        bridge.syncNow()
        fake.answerRead(text: text, sequence: sequence, hasImage: hasImage, rich: rich, ours: ours)
        settle()
    }

    /// The same words copied on the PC with other formatting: they come, once
    /// each, and nothing goes back.
    func testThePCsNewFormattingOfTheSameWordsComes() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("List", html: "<a href='https://old.example'>List</a>")
        bridge.syncNow()
        fake.answerWrite(sequence: 41)
        settle()
        let sent = pasteboard.changeCount
        // The Mac's own, which Windows gives back reworded.
        read("List", sequence: 42, rich: rich("<A HREF=old.example>List</A>"), ours: true)
        XCTAssertEqual(pasteboard.changeCount, sent, "the Mac's copy was replaced by its echo")

        read("List", sequence: 43, rich: rich("<a href='https://new.example'>List</a>"), ours: false)
        XCTAssertEqual(pasteboard.string(forType: .html)?.contains("new.example"), true)
        XCTAssertEqual(pasteboard.string(forType: .string), "List")
        // The same again there is nothing new, and leaves the Mac's alone.
        let brought = pasteboard.changeCount
        read("List", sequence: 44, rich: rich("<a href='https://new.example'>List</a>"), ours: false)
        XCTAssertEqual(pasteboard.changeCount, brought)
        // As plain text it is another copy.
        read("List", sequence: 45, ours: false)
        XCTAssertNil(pasteboard.string(forType: .html))
        let plain = pasteboard.changeCount
        read("List", sequence: 46, ours: false)
        XCTAssertEqual(pasteboard.changeCount, plain)
        XCTAssertEqual(fake.writes.count, 1, "something went back to the PC")
    }

    /// A Mac copy that went plain, and the same words then formatted there.
    func testFormattingGivenToAPlainCopyOnThePCComes() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("List")
        bridge.syncNow()
        fake.answerWrite(sequence: 5)
        settle()
        let sent = pasteboard.changeCount
        read("List", sequence: 6, ours: false)
        XCTAssertEqual(pasteboard.changeCount, sent, "plain there and plain here is no news")
        read("List", sequence: 7, rich: rich("<b>List</b>"), ours: false)
        XCTAssertEqual(pasteboard.string(forType: .html)?.contains("<b>List</b>"), true)
        bridge.syncNow()
        XCTAssertEqual(fake.writes.count, 1)
    }

    /// What the PC's formatting was is remembered for the next stream, or the
    /// same copy would be written over the Mac's at every Switch App.
    func testThePCsFormattingIsKnownToTheNextBridge() {
        fake.name = "PC"
        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        read("List", sequence: 3, rich: rich("<b>List</b>"), ours: false)
        let brought = pasteboard.changeCount
        bridge.stop()
        bridge = makeBridge(settleTime: 0)
        bridge.start(resuming: false)
        read("List", sequence: 4, rich: rich("<b>List</b>"), ours: false)
        XCTAssertEqual(pasteboard.changeCount, brought)
    }

    /// A Mac copy made while the PC's was on its way still wins.
    func testAMacCopyWinsOverThePCsNewFormatting() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("List")
        bridge.syncNow()
        fake.answerWrite(sequence: 5)
        settle()
        bridge.syncNow()
        copyOnTheMac("List", html: "<i>List</i>")
        fake.answerRead(text: "List", sequence: 6, rich: rich("<b>List</b>"), ours: false)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .html), "<i>List</i>")
        bridge.syncNow()
        XCTAssertEqual(fake.richWrites.last?.html, "<i>List</i>")
    }

    /// From a host that does not say whose copy it is, the same words are
    /// taken for the echo of the Mac's, as they always were.
    func testAnOlderHostsFormattingOfTheSameWordsIsLeft() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("List", html: "<b>List</b>")
        bridge.syncNow()
        fake.answerWrite(sequence: 5)
        settle()
        let sent = pasteboard.changeCount
        read("List", sequence: 6, rich: rich("<B>List</B>"), ours: nil)
        XCTAssertEqual(pasteboard.changeCount, sent)
    }

    /// Windows' number can move with nothing copied there. What this Mac put
    /// there is not brought back over what was copied here since and kept here.
    func testTheMacsOwnCopyNeverComesBackOverALaterOne() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("sent")
        bridge.syncNow()
        fake.answerWrite(sequence: 5)
        settle()
        copyAPasswordOnTheMac("hunter2")
        bridge.syncNow()
        let kept = pasteboard.changeCount
        bridge.syncNow()
        fake.answerRead(text: "sent", sequence: 6, ours: true)
        settle()
        XCTAssertEqual(pasteboard.changeCount, kept)
    }

    /// The picture just sent, however late it is reported, is not fetched;
    /// one copied there at once is.
    func testAPictureIsKnownForTheMacsByItsMark() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        pasteboard.clearContents()
        pasteboard.setData(png(), forType: .png)
        bridge.syncNow()
        fake.answerImageWrite(sequence: 4)
        settle()
        read(sequence: 5, hasImage: true, ours: true)
        read(sequence: 6, hasImage: true, ours: true)
        XCTAssertEqual(fake.imageReads, [])

        pasteboard.clearContents()
        pasteboard.setData(png(8), forType: .png)
        bridge.syncNow()
        fake.answerImageWrite(sequence: 7)
        settle()
        read(sequence: 9, hasImage: true, ours: false)
        XCTAssertEqual(fake.imageReads, [9], "a picture copied on the PC was taken for the echo")
        fake.answerImageRead(png(4))
        settle()
        XCTAssertEqual(pasteboard.data(forType: .png), png(4))
    }

    /// One that a combining mark follows is a NUL too.
    func testTextGoesWithoutANULBeforeAMark() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("first\0\u{301} second")
        bridge.syncNow()
        XCTAssertEqual(fake.writes.map { Array($0.utf8) }, [Array("first\u{301} second".utf8)])
    }

    /// Text on Windows ends at a NUL, and what was left of it came back here.
    func testTextGoesWithoutItsNULs() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        copyOnTheMac("first\0second")
        bridge.syncNow()
        XCTAssertEqual(fake.writes, ["firstsecond"])
        fake.answerWrite(sequence: 5)
        settle()
        bridge.syncNow()
        fake.answerRead(text: "firstsecond", sequence: 6)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "first\0second")
    }

    /// Overflowing or non-positive image dimensions never trap or pass as small.
    func testPixelCountGuardsOverflowAndNonPositiveDimensions() {
        XCTAssertEqual(ClipboardBridge.pixelCount(width: 100, height: 200), 20_000)
        XCTAssertNil(ClipboardBridge.pixelCount(width: 0, height: 100))
        XCTAssertNil(ClipboardBridge.pixelCount(width: -4, height: 100))
        XCTAssertNil(ClipboardBridge.pixelCount(width: Int.max, height: 2))
    }

    /// Bytes from the PC must be a real PNG within the pixel limit before they
    /// ever touch the Mac's clipboard.
    func testIncomingNonPNGOrOversizedPictureIsRefusedWithoutClobberingClipboard() {
        XCTAssertTrue(ClipboardBridge.isSafeIncomingPNG(png(4)))
        XCTAssertFalse(ClipboardBridge.isSafeIncomingPNG(Data()))
        XCTAssertFalse(ClipboardBridge.isSafeIncomingPNG(Data("not a png".utf8)))
        let huge = blankPNG(width: 8000, height: 5000)
        XCTAssertFalse(ClipboardBridge.isSafeIncomingPNG(huge))

        // Build a valid JPEG to prove non-PNG image formats are also refused.
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let jpeg = rep.representation(using: .jpeg, properties: [:])!
        XCTAssertFalse(ClipboardBridge.isSafeIncomingPNG(jpeg))

        // Receiving a bad or oversized payload leaves the Mac's clipboard intact.
        copyOnTheMac("keep me")
        bridge.start(resuming: true)
        bridge.syncNow()
        fake.answerRead(sequence: 1)
        settle()

        bridge.syncNow()
        fake.answerRead(sequence: 2, hasImage: true)
        settle()
        XCTAssertEqual(fake.imageReads, [2])
        fake.answerImageRead(huge)
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "keep me")
        XCTAssertNil(pasteboard.data(forType: .png))

        bridge.syncNow()
        XCTAssertEqual(fake.reads.last, 2, "an oversized picture is not fetched again")
        fake.answerRead(sequence: 3, hasImage: true)
        settle()
        XCTAssertEqual(fake.imageReads, [2, 3])
        fake.answerImageRead(Data("spoofed".utf8))
        settle()
        XCTAssertEqual(pasteboard.string(forType: .string), "keep me")
        XCTAssertNil(pasteboard.data(forType: .png))
    }

    /// Re-copying a picture on the Mac after the PC replaced its clipboard
    /// with an oversized picture sends the Mac's picture again instead of
    /// assuming the PC still holds it.
    func testReCopyingMacPictureSendsAgainAfterPCReplacedItWithOversizedPicture() {
        bridge.start(resuming: false)
        streamHasKeyboard = true
        let picture = png(4)
        pasteboard.clearContents()
        pasteboard.setData(picture, forType: .png)
        bridge.syncNow()
        XCTAssertEqual(fake.imageWrites, [picture])
        fake.answerImageWrite(sequence: 4)
        settle()

        // The PC copies an oversized picture that the Mac refuses to paste.
        read(sequence: 5, hasImage: true, ours: false)
        XCTAssertEqual(fake.imageReads, [5])
        fake.answerImageRead(blankPNG(width: 8000, height: 5000))
        settle()

        // Copying the original picture again on the Mac must still push it to the PC.
        pasteboard.clearContents()
        pasteboard.setData(picture, forType: .png)
        bridge.syncNow()
        XCTAssertEqual(fake.imageWrites.count, 2)
    }
}

/// A dropped link or alias is sent as the file it stands for.
final class DroppedAliasTests: XCTestCase {
    func testALinkIsFollowedToItsFile() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("solstream-alias-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appendingPathComponent("log-2026-11-03.log")
        try Data("x".utf8).write(to: target)
        let link = folder.appendingPathComponent("latest.log")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertEqual(try XCTUnwrap(AppWindow.resolvingAlias(link)).resolvingSymlinksInPath().path,
                       target.resolvingSymlinksInPath().path)
        // A plain file is itself.
        XCTAssertEqual(AppWindow.resolvingAlias(target)?.lastPathComponent, "log-2026-11-03.log")
    }
}
