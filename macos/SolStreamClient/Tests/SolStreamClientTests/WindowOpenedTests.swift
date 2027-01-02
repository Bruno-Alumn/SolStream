import XCTest
@testable import AgentChannel

/// `windowOpened`: a window a streamed application opened on the PC, which the
/// host tells only a Mac that lists the push.
final class WindowOpenedTests: XCTestCase {

    private func decode(_ text: String) -> OpenedWindow? {
        guard case .message(let message, _) = AgentConnection.read(line: Data(text.utf8)) else {
            XCTFail("the line did not parse: \(text)")
            return nil
        }
        return AgentConnection.openedWindow(from: message)
    }

    func testAnOwnedDialogIsRead() throws {
        let opened = try XCTUnwrap(decode(
            #"{"type":"windowOpened","id":263412,"parent":131330,"pid":4120,"owned":true,"#
            + #""x":-1200,"y":340,"w":640,"h":480,"title":"Save As"}"#))
        XCTAssertEqual(opened, OpenedWindow(id: 263412, parent: 131330, pid: 4120, owned: true,
                                            x: -1200, y: 340, width: 640, height: 480,
                                            title: "Save As"))
    }

    func testAWindowOpenedByTheMacIsReadWithItsTitle() throws {
        let opened = try XCTUnwrap(decode(
            #"{"type":"windowOpened","id":4294967295,"parent":7,"pid":9,"owned":false,"#
            + #""x":0,"y":0,"w":1280,"h":900,"title":"Sign in — アカウント \"x\""}"#))
        XCTAssertEqual(opened.id, 4_294_967_295)
        XCTAssertEqual(opened.parent, 7)
        XCTAssertFalse(opened.owned)
        XCTAssertEqual(opened.title, "Sign in — アカウント \"x\"")
    }

    func testAPopUpIsSaidSo() throws {
        let menu = try XCTUnwrap(decode(
            #"{"type":"windowOpened","id":5,"parent":7,"owned":true,"popup":true,"#
            + #""x":0,"y":0,"w":200,"h":300,"title":""}"#))
        XCTAssertTrue(menu.popup)
        let dialog = try XCTUnwrap(decode(
            #"{"type":"windowOpened","id":6,"parent":7,"owned":true,"popup":false,"w":1,"h":1}"#))
        XCTAssertFalse(dialog.popup)
        // A host from before the field: not a pop-up.
        let old = try XCTUnwrap(decode(#"{"type":"windowOpened","id":6,"parent":7,"w":1,"h":1}"#))
        XCTAssertFalse(old.popup)
    }

    func testWithoutAnIdOrAParentItIsNothing() {
        XCTAssertNil(decode(#"{"type":"windowOpened","parent":7,"x":0,"y":0,"w":1,"h":1}"#))
        XCTAssertNil(decode(#"{"type":"windowOpened","id":5,"x":0,"y":0,"w":1,"h":1}"#))
        XCTAssertNil(decode(#"{"type":"windowOpened","id":0,"parent":7}"#))
        XCTAssertNil(decode(#"{"type":"windowOpened","id":"5","parent":7}"#))
        XCTAssertNil(decode(#"{"type":"closed","id":5,"parent":7}"#))
    }

    func testWhatIsMissingReadsAsNothing() throws {
        let opened = try XCTUnwrap(decode(#"{"type":"windowOpened","id":5,"parent":7,"w":-3}"#))
        XCTAssertEqual(opened, OpenedWindow(id: 5, parent: 7, pid: 0, owned: false,
                                            x: 0, y: 0, width: 0, height: 0, title: ""))
    }

    /// Listed, so a host sends it -- and only because it is handled, and
    /// passed over when garbled rather than costing the connection.
    func testItIsListedAndPassedOverWhenGarbled() {
        XCTAssertTrue(AgentConnection.understoodPushes.split(separator: " ")
            .contains("windowOpened"))
        XCTAssertTrue(AgentConnection.skippablePushes.contains("windowOpened"))
        let text = #"{"type":"windowOpened","id":7,"parent":"#
        guard case .unreadablePush(let named) = AgentConnection.read(line: Data(text.utf8)) else {
            return XCTFail("a garbled windowOpened should have been passed over")
        }
        XCTAssertEqual(named, "windowOpened")
    }

    func testResettingTheCallbacksLetsGoOfIt() {
        let agent = AgentConnection(host: "::1", port: 1)
        agent.onState = { _ in }
        agent.onDisplays = { _ in }
        agent.onCursorShape = { _ in }
        agent.onWindowClosed = { _ in }
        agent.onReconnected = {}
        agent.onMoved = { _ in }
        agent.onWindowsChanged = {}
        agent.onWindowTitle = { _, _ in }
        agent.onAttention = { _ in }
        agent.onFullScreen = { _, _ in }
        agent.onResized = { _, _ in }
        agent.onWindowOpened = { _ in }
        agent.onInputBlocked = { _, _ in }
        agent.onKeyboardElsewhere = { _ in }
        agent.onPushesReset = {}
        agent.onDisplaysChanged = {}
        agent.onOpenLink = { _ in }
        agent.onFileOffer = { _, _, _ in }
        agent.onOccluded = { _, _ in }
        agent.resetCallbacks()
        XCTAssertNil(agent.onState)
        XCTAssertNil(agent.onDisplays)
        XCTAssertNil(agent.onCursorShape)
        XCTAssertNil(agent.onWindowClosed)
        XCTAssertNil(agent.onReconnected)
        XCTAssertNil(agent.onMoved)
        XCTAssertNil(agent.onWindowsChanged)
        XCTAssertNil(agent.onWindowTitle)
        XCTAssertNil(agent.onAttention)
        XCTAssertNil(agent.onFullScreen)
        XCTAssertNil(agent.onResized)
        XCTAssertNil(agent.onWindowOpened)
        XCTAssertNil(agent.onInputBlocked)
        XCTAssertNil(agent.onKeyboardElsewhere)
        XCTAssertNil(agent.onPushesReset)
        XCTAssertNil(agent.onDisplaysChanged)
        XCTAssertNil(agent.onOpenLink)
        XCTAssertNil(agent.onFileOffer)
        XCTAssertNil(agent.onOccluded)
    }

    /// `disconnect()` breaks any closure retain cycle, including on the newer
    /// input-block and reconnect-reset push callbacks.
    func testDisconnectBreaksCallbackRetainCycles() {
        weak var weakAgent: AgentConnection?
        autoreleasepool {
            let agent = AgentConnection(host: "::1", port: 1)
            weakAgent = agent
            agent.onInputBlocked = { _, _ in _ = agent }
            agent.onKeyboardElsewhere = { _ in _ = agent }
            agent.onPushesReset = { _ = agent }
            agent.disconnect()
        }
        let deadline = Date().addingTimeInterval(2)
        while weakAgent != nil, Date() < deadline { usleep(10_000) }
        XCTAssertNil(weakAgent)
    }

    /// Clipboard picture replies with out-of-range totals or offsets are
    /// refused before any arithmetic can overflow.
    func testClipboardImagePartRefusesOutOfRangeTotalsAndOffsets() {
        let validChunk = Data("abc".utf8).base64EncodedString()
        let bigChunk = Data(repeating: 0x41, count: 80).base64EncodedString()

        XCTAssertNotNil(AgentConnection.clipboardImagePart(
            ["ok": true, "total": 3, "offset": 0, "data": validChunk], expectedOffset: 0))
        XCTAssertNotNil(AgentConnection.clipboardImagePart(
            ["ok": true, "total": 100, "offset": 20, "data": bigChunk], expectedOffset: 20))

        // Int.max total + >64-byte chunk used to trap on `offset + end.count`.
        XCTAssertNil(AgentConnection.clipboardImagePart(
            ["ok": true, "total": Int.max, "offset": 0, "data": validChunk], expectedOffset: 0))
        XCTAssertNil(AgentConnection.clipboardImagePart(
            ["ok": true, "total": Int.max, "offset": Int.max - 64, "data": bigChunk],
            expectedOffset: Int.max - 64))
        XCTAssertNil(AgentConnection.clipboardImagePart(
            ["ok": true, "total": AgentConnection.maxClipboardImageBytes + 1, "offset": 0, "data": validChunk],
            expectedOffset: 0))
        XCTAssertNil(AgentConnection.clipboardImagePart(
            ["ok": true, "total": 0, "offset": 0, "data": validChunk], expectedOffset: 0))
        XCTAssertNil(AgentConnection.clipboardImagePart(
            ["ok": true, "total": -1, "offset": 0, "data": validChunk], expectedOffset: 0))
        XCTAssertNil(AgentConnection.clipboardImagePart(
            ["ok": true, "total": 2, "offset": 0, "data": validChunk], expectedOffset: 0))
        XCTAssertNil(AgentConnection.clipboardImagePart(
            ["ok": true, "total": 10, "offset": 8, "data": validChunk], expectedOffset: 8))
        XCTAssertNil(AgentConnection.clipboardImagePart(
            ["ok": true, "total": 10, "offset": -1, "data": validChunk], expectedOffset: -1))
    }
}
