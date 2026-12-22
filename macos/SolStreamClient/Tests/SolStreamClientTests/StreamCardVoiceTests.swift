import XCTest
@testable import SolStreamClient

/// The card over the picture is said to VoiceOver when it changes, and only
/// then: every stream window is given the same card, and given it again
/// while it stays.
final class StreamCardVoiceTests: XCTestCase {
    func testAnEndedStreamIsSaidOnceForAllItsWindows() {
        var voice = StreamCardVoice()
        XCTAssertEqual(voice.ended("Lost the connection", detail: "The PC stopped answering."),
                       "Lost the connection. The PC stopped answering.")
        // The second window, and the same ending reported again.
        XCTAssertNil(voice.ended("Lost the connection", detail: "The PC stopped answering."))
        XCTAssertNil(voice.ended("Lost the connection", detail: "The PC stopped answering."))
        // Other words are other news.
        XCTAssertEqual(voice.ended("Can't reconnect", detail: nil), "Can't reconnect")
    }

    /// Try Again, the card gone, and the same ending after it is said again.
    func testTheSameEndingAfterTheCardWentIsSaidAgain() {
        var voice = StreamCardVoice()
        XCTAssertNotNil(voice.ended("Lost the stream", detail: "It stopped."))
        voice.cleared()
        XCTAssertEqual(voice.ended("Lost the stream", detail: "It stopped."),
                       "Lost the stream. It stopped.")
    }

    /// A busy card is said by its title once it has stayed, whatever its
    /// detail goes on to count.
    func testABusyCardIsSaidOnceByItsTitle() {
        var voice = StreamCardVoice()
        XCTAssertTrue(voice.isNew("Reconnecting…"))
        XCTAssertEqual(voice.settled("Reconnecting…"), "Reconnecting…")
        XCTAssertFalse(voice.isNew("Reconnecting…"), "said again as its detail counted on")
        XCTAssertNil(voice.settled("Reconnecting…"), "the second window said it too")
        XCTAssertTrue(voice.isNew("Waiting for video"))
        voice.cleared()
        XCTAssertTrue(voice.isNew("Reconnecting…"), "a new stall is news")
    }

    /// An ending over a busy card replaces it, and the busy card after an
    /// ending is new.
    func testBusyAndEndedReplaceEachOther() {
        var voice = StreamCardVoice()
        XCTAssertNotNil(voice.settled("Reconnecting…"))
        XCTAssertNotNil(voice.ended("Can't reconnect", detail: "The PC is not answering."))
        XCTAssertTrue(voice.isNew("Reconnecting…"))
    }

    func testTheTitleAndDetailReadAsTwoSentences() {
        XCTAssertEqual(StreamCardVoice.sentence("Lost the stream", "Try again."),
                       "Lost the stream. Try again.")
        XCTAssertEqual(StreamCardVoice.sentence("Reconnecting…", "waiting"), "Reconnecting… waiting")
        XCTAssertEqual(StreamCardVoice.sentence("Stream failed", nil), "Stream failed")
        XCTAssertEqual(StreamCardVoice.sentence("Stream failed", ""), "Stream failed")
        XCTAssertEqual(StreamCardVoice.sentence("", "Only this"), "Only this")
        XCTAssertNil({ var voice = StreamCardVoice(); return voice.ended("", detail: nil) }())
    }
}
