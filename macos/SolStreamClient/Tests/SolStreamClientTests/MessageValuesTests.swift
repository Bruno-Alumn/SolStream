import XCTest
@testable import AgentChannel
@testable import SolStreamClient

/// Places, lengths and names as a PC sends them: right ones in a form this Mac
/// did not expect, and wrong ones.
final class MessageValuesTests: XCTestCase {
    private func read(_ text: String, file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
        guard case .message(let message, _) = AgentConnection.read(line: Data(text.utf8)) else {
            XCTFail("the line did not parse: \(text)", file: file, line: line)
            throw XCTSkip()
        }
        return message
    }

    // MARK: - Right to left

    /// On a Hebrew or an Arabic Windows a window counts from its right edge:
    /// the host's `x` is that edge, and the width is below zero. Its dialogs
    /// read as having no size and were never shown.
    func testADialogLaidOutFromRightToLeftIsShown() throws {
        let opened = try XCTUnwrap(AgentConnection.openedWindow(from: read(
            #"{"type":"windowOpened","id":900,"parent":42,"pid":9,"owned":true,"#
            + #""x":2900,"y":300,"w":-1880,"h":1100,"title":"שמירה בשם"}"#)))
        XCTAssertEqual(Follow.frame(of: opened), CGRect(x: 1020, y: 300, width: 1880, height: 1100))
        XCTAssertEqual(Follow.decide(opened, streamed: [42], mirrored: [],
                                     display: CGRect(x: 0, y: 0, width: 3600, height: 2338)), .mirror)
    }

    func testAWindowLaidOutFromRightToLeftIsWhereItIs() throws {
        let status = try AgentConnection.windowStatus(
            from: read(#"{"type":"window","alive":true,"x":2900,"y":300,"w":-1880,"h":1100}"#), alive: true)
        XCTAssertEqual(status.frame, CGRect(x: 1020, y: 300, width: 1880, height: 1100))
        let listed = try XCTUnwrap(AgentConnection.parseWindow(
            read(#"{"id":7,"x":-500,"y":-20,"w":-800,"h":600,"naturalW":-1600,"naturalH":1200,"title":"מסמך"}"#)))
        XCTAssertEqual([listed.x, listed.y, listed.width, listed.height], [-1300, -20, 800, 600])
        XCTAssertEqual(listed.naturalSize, CGSize(width: 1600, height: 1200), "its size on the capture display")
    }

    // MARK: - Numbers no desktop has

    /// One this large stopped the app where the window's right edge was worked
    /// out, or where a place was made an `Int` again.
    func testAPlaceNoDesktopHasIsNone() throws {
        for number in ["9223372036854775807", "-9223372036854775808", "1e30", "4294967296", "1000001"] {
            for key in ["x", "y", "w", "h"] {
                var place = ["x": "10", "y": "20", "w": "640", "h": "480"]
                place[key] = number
                let fields = place.map { "\"\($0.key)\":\($0.value)" }.joined(separator: ",")
                let status = try AgentConnection.windowStatus(
                    from: read(#"{"type":"window","alive":true,\#(fields)}"#), alive: true)
                XCTAssertNil(status.frame, fields)
                XCTAssertNil(AgentConnection.parseWindow(try read(#"{"id":7,\#(fields)}"#)), fields)
                XCTAssertEqual(AgentConnection.parseDisplays(
                    try read(#"{"type":"displays","displays":[{"name":"D",\#(fields)}]}"#)), [], fields)

                let opened = try XCTUnwrap(AgentConnection.openedWindow(from: read(
                    #"{"type":"windowOpened","id":900,"parent":42,"owned":true,\#(fields)}"#)))
                let followed = RemoteWindow.following(opened)
                XCTAssertEqual([followed.x, followed.y, followed.width, followed.height], [0, 0, 0, 0], fields)
                XCTAssertEqual(Follow.decide(opened, streamed: [42], mirrored: [],
                                             display: CGRect(x: 0, y: 0, width: 3600, height: 2338)),
                               .ignore("it has no size"), fields)
            }
        }
    }

    /// The furthest Windows itself puts anything, a minimized window among it.
    func testEveryPlaceWindowsHasIsKept() throws {
        for (x, y, w, h) in [(-32000, -32000, 0, 0), (-32768, 32767, 32767, 32767), (0, 0, 65535, 1)] {
            let status = try AgentConnection.windowStatus(
                from: read(#"{"type":"window","x":\#(x),"y":\#(y),"w":\#(w),"h":\#(h)}"#), alive: true)
            XCTAssertEqual(status.frame, CGRect(x: x, y: y, width: w, height: h))
        }
    }

    // MARK: - Names

    /// A window's title may hold line breaks. In the app list they pushed the
    /// name out of its row, and out of the window's own title bar.
    func testATitleIsOnOneLine() throws {
        let title = #"Saving\r\nreport.docx\n\n — Word\u2028(2)\n"#
        let expected = "Saving report.docx  — Word (2)"
        let listed = try XCTUnwrap(AgentConnection.parseWindow(
            read(#"{"id":7,"x":0,"y":0,"w":10,"h":10,"occludedBy":"a\nb","title":"\#(title)"}"#)))
        XCTAssertEqual(listed.title, expected)
        XCTAssertEqual(listed.occludedBy, "a b")
        let opened = try XCTUnwrap(AgentConnection.openedWindow(from: read(
            #"{"type":"windowOpened","id":900,"parent":42,"title":"\#(title)"}"#)))
        XCTAssertEqual(opened.title, expected)
        let status = try AgentConnection.windowStatus(
            from: read(#"{"type":"window","occluded":true,"occludedBy":"a\nb"}"#), alive: true)
        XCTAssertEqual(status.occludedBy, "a b")
    }

    /// Everything else in a title is the PC's own.
    func testATitleOnOneLineIsLeftAsItIs() throws {
        for title in ["", " ", "  two  spaces  ", "report.docx - Word", "tab\there", "セキュリティ", "é 👩‍👩‍👧 שלום"] {
            let message: [String: Any] = ["title": title]
            XCTAssertEqual(message.line("title"), title)
        }
        XCTAssertNil(([:] as [String: Any]).line("title"))
        XCTAssertNil((["title": 7] as [String: Any]).line("title"))
    }
}
