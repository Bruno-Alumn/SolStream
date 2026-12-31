import AppKit
import XCTest
import DesignSystem
@testable import SolStreamClient

/// The connect window's hint is held at two lines, so every hint has to fit
/// in two: the ones cut off before were the ones saying how to get past a
/// problem.
final class ConnectHintTests: XCTestCase {
    func testEveryHintFitsInTwoLines() {
        // A long MagicDNS name, and two found PCs, as long as real ones get.
        let hints = ConnectHint.all(address: "desktop-k3j9qx.tail1a2b3c.ts.net",
                                    names: "DESKTOP-K3J9QX, GAMING-RIG")
        // A little narrower than the label, for the text field's own insets.
        let width = ConnectHint.width - 6
        let twoLines = ceil(DS.body.boundingRectForFont.height) * 2
        for hint in hints {
            let height = NSAttributedString(string: hint, attributes: [.font: DS.body])
                .boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                              options: [.usesLineFragmentOrigin, .usesFontLeading]).height
            XCTAssertLessThanOrEqual(ceil(height), twoLines, "too long for two lines: \(hint)")
        }
    }

    /// VoiceOver is told that the PC answers, which only the row shows.
    func testAnAnswerIsSpoken() {
        XCTAssertTrue(ConnectHint.spoken(ConnectHint.paired).hasPrefix("Paired and answering."))
        for hint in [ConnectHint.asleep, ConnectHint.notAnswering, ConnectHint.keptOffNetwork] {
            XCTAssertFalse(hint.contains("Not answering"), "said twice on screen: \(hint)")
            XCTAssertTrue(ConnectHint.spoken(hint).hasPrefix("Not answering."))
        }
        XCTAssertEqual(ConnectHint.spoken(ConnectHint.waking), ConnectHint.waking)
    }

    /// A PC answering at once is not "0 ms" away.
    func testAnAnswerInUnderAMillisecond() {
        XCTAssertEqual(ConnectWindow.latencyText(0.0004), "<1 ms")
        XCTAssertEqual(ConnectWindow.latencyText(0.001), "1 ms")
        XCTAssertEqual(ConnectWindow.latencyText(0.0149), "14 ms")
    }

    /// The search is said to have found nothing only once it has had its time,
    /// and only to somebody who has not named a PC.
    func testTheSearchIsGivenItsTime() {
        let since = Date(timeIntervalSince1970: 1000)
        func inVain(_ address: String, after seconds: TimeInterval) -> Bool {
            ConnectWindow.hasSearchedInVain(since: since, address: address,
                                            now: since.addingTimeInterval(seconds))
        }
        XCTAssertFalse(inVain("", after: 5))
        XCTAssertTrue(inVain("", after: ConnectWindow.searchWait))
        XCTAssertFalse(inVain("192.168.1.20", after: 60))
        XCTAssertFalse(ConnectWindow.hasSearchedInVain(since: nil, address: ""))
    }

    /// A failed first connection is tried again often for a minute, then seldom.
    func testAFailedFirstConnectionIsTriedAgain() {
        XCTAssertEqual((1...12).map(FirstConnection.retryAfter).reduce(0, +), 60)
        XCTAssertEqual(FirstConnection.retryAfter(failures: 13), 30)
    }
}
