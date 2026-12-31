import AppKit
import XCTest
@testable import AgentChannel
@testable import MediaSession
@testable import SolStreamClient

/// The PC picker's spoken value, the stream-ended message, and what is
/// remembered at quit.
final class UIPolishTwoTests: XCTestCase {
    func testThePickerSaysWhatIsKnownOfThePC() {
        XCTAssertEqual(HostDropdown.spokenValue(title: "DESKTOP", detail: [.words("Not answering")]),
                       "DESKTOP, Not answering")
        XCTAssertEqual(HostDropdown.spokenValue(title: "DESKTOP", detail: []), "DESKTOP")
        // Commas between parts, not the line's dots, and no round trip.
        XCTAssertEqual(HostDropdown.spokenValue(
            title: "DESKTOP",
            detail: [.data("192.168.1.5"), .words("Paired"), .data("14 ms")]),
            "DESKTOP, 192.168.1.5, Paired")
    }

    func testTheClosedPickerReadsItsDetail() {
        let dropdown = HostDropdown()
        dropdown.setSelection(address: "10.0.0.2", name: "DESKTOP",
                              detail: [.words("Not answering")], dotState: .idle)
        let value = dropdown.accessibilityValue() as? String ?? ""
        XCTAssertTrue(value.hasPrefix("DESKTOP"), value)
        XCTAssertTrue(value.contains("Not answering"), value)
    }

    /// Try Again opens an app again, and says so; a whole display has none,
    /// and goes back to the app list.
    func testTheEndedMessageSaysWhatTryAgainDoes() {
        for reason in [MediaClient.EndReason.hostEnded, .silent, .neverHeard] {
            XCTAssertTrue(StreamSession.endedMessage(reason, reopens: true)
                .hasSuffix("Try Again opens the app again."))
            XCTAssertTrue(StreamSession.endedMessage(reason, reopens: false)
                .hasSuffix("Try Again goes back to the app list."))
        }
        XCTAssertTrue(StreamSession.endedMessage(.hostEnded, reopens: true)
            .hasPrefix("The PC ended the stream."))
        XCTAssertTrue(StreamSession.endedMessage(.silent, reopens: true)
            .hasPrefix("The PC stopped sending the picture."))
    }

    /// A stream that heard nothing at all says so, and names the port the PC
    /// gave for it: the control connection worked, so the PC is there.
    func testAStreamThatNeverHeardThePCNamesThePort() {
        let ended = StreamSession.endedMessage(.neverHeard, reopens: true, port: 50123)
        XCTAssertTrue(ended.hasPrefix("Nothing from the PC reached this Mac."), ended)
        XCTAssertTrue(ended.contains("UDP port 50123"), ended)
        XCTAssertFalse(ended.contains("stopped sending"), ended)

        let lost = StreamSession.lostDetail(pc: "DESKTOP", heardHost: false, port: 47631)
        XCTAssertTrue(lost.hasPrefix("Nothing from DESKTOP reached this Mac."), lost)
        XCTAssertTrue(lost.contains("UDP port 47631"), lost)
        XCTAssertTrue(lost.hasSuffix("then choose Try Again."), lost)

        // One that did hear it keeps the card it had.
        let quiet = StreamSession.lostDetail(pc: "DESKTOP", heardHost: true, port: 47631)
        XCTAssertTrue(quiet.hasPrefix("DESKTOP answers but sends no picture."), quiet)
        XCTAssertFalse(quiet.contains("47631"), quiet)
    }

    func testSilenceWithNothingEverHeardIsItsOwnReason() {
        XCTAssertEqual(MediaClient.silenceReason(datagramsReceived: 0), .neverHeard)
        XCTAssertEqual(MediaClient.silenceReason(datagramsReceived: 1), .silent)
    }

    func testQuitRemembersWhatIsOnScreenOrStillOpening() {
        let notepad = AppLink(host: "pc", app: RemoteApp(name: "Notepad", path: #"C:\Notepad.lnk"#))
        let excel = AppLink(host: "pc", app: RemoteApp(name: "Excel", path: #"C:\Excel.lnk"#))
        XCTAssertEqual(AppDelegate.linkToRemember(streaming: notepad, waitingToOpen: excel), notepad)
        XCTAssertEqual(AppDelegate.linkToRemember(streaming: nil, waitingToOpen: excel), excel)
        XCTAssertNil(AppDelegate.linkToRemember(streaming: nil, waitingToOpen: nil))
    }
}
