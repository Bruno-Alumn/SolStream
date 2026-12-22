import AppKit
import XCTest
@testable import VideoDecoder

/// Return presses Try Again on an error card, and nothing else.
final class ErrorCardKeyTests: XCTestCase {
    private func view(retries: @escaping () -> Void) -> MetalView {
        let view = MetalView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        view.onRetry = retries
        return view
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func testReturnPressesTryAgainOnceTheCardHasBeenUpAMoment() {
        var retried = 0
        let view = view { retried += 1 }
        view.setError("Lost the connection")
        XCTAssertFalse(view.pressErrorButton(now: now),
                       "a Return typed as the stream dropped must not retry")
        XCTAssertEqual(retried, 0)
        XCTAssertTrue(view.pressErrorButton(now: now + MetalView.errorKeyDelay + 0.1))
        XCTAssertEqual(retried, 1)
    }

    /// The card's words changing does not start the wait again.
    func testAnErrorCardSaidAgainKeepsItsTime() {
        var retried = 0
        let view = view { retried += 1 }
        view.setError("Lost the connection")
        let later = now + MetalView.errorKeyDelay + 0.1
        view.setError("Lost the connection", detail: "The PC stopped answering.")
        XCTAssertTrue(view.pressErrorButton(now: later))
        XCTAssertEqual(retried, 1)
    }

    func testReturnIsNotForABusyCardOrNoCard() {
        var retried = 0
        let view = view { retried += 1 }
        let later = now + 60
        // The card a fresh view starts with, and a busy one with its way out.
        XCTAssertFalse(view.pressErrorButton(now: later))
        view.setStatus("Reconnecting…")
        view.offerWayOut()
        XCTAssertFalse(view.pressErrorButton(now: later),
                       "Return went Back to Apps from a stream that was only waiting")
        view.setError("Stream failed")
        view.hideStatus()
        XCTAssertFalse(view.pressErrorButton(now: later))
        XCTAssertEqual(retried, 0)
    }

    func testAnErrorCardWithNoButtonTakesNoKey() {
        let view = MetalView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        view.setError("Stream failed")
        XCTAssertFalse(view.pressErrorButton(now: now + 60))
    }
}
