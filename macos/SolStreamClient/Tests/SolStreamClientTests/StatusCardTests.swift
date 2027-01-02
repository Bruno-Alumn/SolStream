import AppKit
import CoreVideo
import XCTest
@testable import VideoDecoder

/// A frame handed over before a card went up is drawn under the card; it does
/// not take the card down.
final class StatusCardTests: XCTestCase {
    private func pixelBuffer() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferMetalCompatibilityKey: true,
                          kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA,
                            attributes, &buffer)
        return try XCTUnwrap(buffer)
    }

    private func drainMain() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
    }

    func testAFrameFromBeforeTheCardLeavesItUp() throws {
        let view = MetalView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        view.displayFrame(try pixelBuffer())
        view.setStatus("Applying settings…")
        drainMain()
        XCTAssertTrue(view.isShowingStatus)
    }

    func testAFrameAfterTheCardTakesItDown() throws {
        let view = MetalView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        view.setStatus("Waiting for video")
        view.displayFrame(try pixelBuffer())
        drainMain()
        XCTAssertFalse(view.isShowingStatus)
    }

    /// A frame arriving while the window is off-screen/occluded neither hides
    /// the status card nor drops the frame before the window becomes visible.
    func testOccludedWindowKeepsFrameAndStatusCard() throws {
        _ = NSApplication.shared
        let view = MetalView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        XCTAssertFalse(window.occlusionState.contains(.visible))

        view.setStatus("Waiting for video")
        view.displayFrame(try pixelBuffer())
        drainMain()
        XCTAssertTrue(view.isShowingStatus, "status card dismissed before any frame drew")
        XCTAssertTrue(view.hasPendingFrame, "pending frame dropped on occlusion race")

        // When the view becomes drawable again, setDrawingPaused(false) must
        // flush the stashed frame even when drawingPaused was never true.
        window.contentView = nil
        view.setDrawingPaused(false)
        XCTAssertFalse(view.hasPendingFrame, "stashed frame remained stranded after becoming visible")
        XCTAssertFalse(view.isShowingStatus, "stashed frame should dismiss the status card once drawn")
    }

    /// An out-of-bounds crop draws nothing and must leave the status card up.
    func testEmptyCropDoesNotHideStatusCard() throws {
        let view = MetalView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        view.sourceRect = CGRect(x: 9999, y: 9999, width: 100, height: 100)
        view.setStatus("Waiting for video")
        view.displayFrame(try pixelBuffer())
        drainMain()
        XCTAssertTrue(view.isShowingStatus, "empty crop dismissed the status card")
    }

    /// An error says the stream has ended; a frame still arriving does not
    /// take it, or its Try Again, away.
    func testAFrameLeavesAnErrorUp() throws {
        let view = MetalView(frame: CGRect(x: 0, y: 0, width: 64, height: 64))
        view.setError("Lost the connection")
        view.displayFrame(try pixelBuffer())
        drainMain()
        XCTAssertTrue(view.isShowingStatus)
        // Taken down when the app says so.
        view.hideStatus()
        XCTAssertFalse(view.isShowingStatus)
    }

    private func visibleButtons(in view: NSView) -> [String] {
        var found: [String] = []
        func walk(_ v: NSView) {
            if let button = v as? NSButton, !button.isHiddenOrHasHiddenAncestor { found.append(button.title) }
            v.subviews.forEach(walk)
        }
        walk(view)
        return found
    }

    /// A busy card that has lasted offers the way back to the apps beside its
    /// spinner; an error after it says Try Again, as before.
    func testALingeringBusyCardOffersAWayOut() {
        let view = MetalView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        view.onRetry = {}
        view.setStatus("Reconnecting…", detail: "Waiting for the PC to answer.")
        XCTAssertEqual(visibleButtons(in: view), [])
        view.offerWayOut()
        XCTAssertEqual(visibleButtons(in: view), ["Back to Apps"])
        view.setError("Lost the connection")
        XCTAssertEqual(visibleButtons(in: view), ["Try Again"])
    }

    /// Without a way back to offer, nothing is offered.
    func testNoWayOutWithoutAHandler() {
        let view = MetalView(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        view.setStatus("Reconnecting…")
        view.offerWayOut()
        XCTAssertEqual(visibleButtons(in: view), [])
    }

    private func labels(in view: NSView) -> [NSTextField] {
        view.subviews.flatMap { labels(in: $0) + [$0 as? NSTextField].compactMap { $0 } }
            .filter { !$0.isHiddenOrHasHiddenAncestor && !$0.stringValue.isEmpty }
    }

    /// The longest thing the card says, but for a PC with a longer name.
    private let longest = "The stream from LIVING-ROOM-DESKTOP stopped 5 times in two minutes. Check the "
        + "PC isn't locked or short of memory, and that no other Mac is connecting to it, then "
        + "choose Try Again."

    /// Centred and wider than the window, the card lost both ends of every
    /// line in a narrow one. All of it is inside, whatever the size, and the
    /// window keeps its size: the application on the PC follows it.
    func testTheCardStaysInsideTheWindow() throws {
        _ = NSApplication.shared
        for size in [CGSize(width: 320, height: 172), CGSize(width: 320, height: 240),
                     CGSize(width: 480, height: 320), CGSize(width: 1200, height: 800)] {
            for busy in [false, true] {
                let view = MetalView(frame: CGRect(origin: .zero, size: size))
                let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .resizable],
                                      backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                window.contentView = view
                view.onRetry = {}
                if busy {
                    view.setStatus("Connecting to LIVING-ROOM-DESKTOP", detail: longest)
                    view.offerWayOut()
                } else {
                    view.setError("Lost the connection to LIVING-ROOM-DESKTOP", detail: longest)
                }
                window.layoutIfNeeded()
                XCTAssertEqual(view.frame.size, size, "the card resized the window")
                let words = labels(in: view)
                XCTAssertGreaterThanOrEqual(words.count, 2)
                for label in words {
                    let frame = label.convert(label.bounds, to: view)
                    XCTAssertTrue(view.bounds.insetBy(dx: 8, dy: 8).contains(frame),
                                  "\(label.stringValue) at \(frame) in \(size)")
                    XCTAssertGreaterThanOrEqual(frame.height, 14, "a sliver of \(label.stringValue) in \(size)")
                }
            }
        }
    }

    /// What to do is the last sentence, so all of it shows, and follows the
    /// window as it is made narrower and wider again.
    func testTheWholeExplanationShows() throws {
        let view = MetalView(frame: CGRect(x: 0, y: 0, width: 900, height: 600))
        view.onRetry = {}
        view.setError("The stream keeps stopping", detail: longest)
        for size in [CGSize(width: 900, height: 600), CGSize(width: 320, height: 240),
                     CGSize(width: 900, height: 600)] {
            view.setFrameSize(size)
            view.layoutSubtreeIfNeeded()
            let detail = try XCTUnwrap(labels(in: view).first { $0.stringValue == longest })
            let cell = try XCTUnwrap(detail.cell?.copy() as? NSTextFieldCell)
            cell.truncatesLastVisibleLine = false
            let needed = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: detail.frame.width,
                                                         height: .greatestFiniteMagnitude)).height
            XCTAssertGreaterThanOrEqual(detail.frame.height, needed - 0.5, "cut short in \(size)")
        }
    }
}
