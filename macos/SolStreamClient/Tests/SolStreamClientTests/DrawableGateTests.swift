import AppKit
import CoreVideo
import QuartzCore
import XCTest
@testable import VideoDecoder

/// The picture kept while the display has all it can take: drawn as soon as
/// it has shown one, and never kept for good.
final class DrawableGateTests: XCTestCase {

    func testItClosesWithThreeOnTheirWayAndOpensAsOneIsShown() {
        var gate = DrawableGate()
        XCTAssertTrue(gate.isOpen(at: 0))
        let first = gate.handOver(at: 0)
        _ = gate.handOver(at: 0.001)
        XCTAssertTrue(gate.isOpen(at: 0.002))
        _ = gate.handOver(at: 0.002)
        XCTAssertFalse(gate.isOpen(at: 0.003))
        gate.shown(first)
        XCTAssertTrue(gate.isOpen(at: 0.003))
        // Told twice, it counts once.
        _ = gate.handOver(at: 0.004)
        gate.shown(first)
        XCTAssertFalse(gate.isOpen(at: 0.004))
    }

    func testItOpensThoughNothingIsEverSaidToBeShown() throws {
        var gate = DrawableGate()
        for _ in 0..<3 { _ = gate.handOver(at: 10) }
        let opensAt = try XCTUnwrap(gate.opensAt)
        XCTAssertFalse(gate.isOpen(at: opensAt - 0.001))
        XCTAssertTrue(gate.isOpen(at: opensAt))
        XCTAssertNil(gate.opensAt)
    }

    /// A view with a card up and the display full, and a frame handed to it.
    /// The card goes when a frame is drawn, which is how the tests know.
    private func viewWithAFrameKept() throws -> (view: MetalView, handedOver: [Int]) {
        let view = MetalView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        view.setStatus("Connecting")
        // Long patience, so that a slow machine does not open it by itself.
        let ids = (0..<3).map { _ in view.gate.handOver(at: CACurrentMediaTime() + 60) }
        view.displayFrame(try frame())
        spin(0.05)
        XCTAssertTrue(view.isShowingStatus, "drawn with the display full")
        return (view, ids)
    }

    func testAKeptFrameIsDrawnOnceTheDisplayHasShownOne() throws {
        let (view, ids) = try viewWithAFrameKept()
        view.drawableShown(ids[0])
        XCTAssertTrue(spin(until: { !view.isShowingStatus }))
    }

    /// Hidden and seen again, it is drawn there and then.
    func testAKeptFrameIsDrawnAtOnceWhenTheWindowIsSeenAgain() throws {
        let (view, _) = try viewWithAFrameKept()
        view.setDrawingPaused(true)
        view.setDrawingPaused(false)
        XCTAssertFalse(view.isShowingStatus)
    }

    /// The last frame of a burst, with no word from the display and nothing
    /// after it to draw it.
    func testAKeptFrameIsDrawnThoughNoWordComes() throws {
        let view = MetalView(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
        view.setStatus("Connecting")
        for _ in 0..<3 { _ = view.gate.handOver(at: CACurrentMediaTime()) }
        view.displayFrame(try frame())
        XCTAssertTrue(spin(until: { !view.isShowingStatus }))
    }

    private func frame() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:],
                             kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &buffer)
        return try XCTUnwrap(buffer)
    }

    private func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date() + seconds)
    }

    private func spin(until done: () -> Bool) -> Bool {
        let end = Date() + 5
        while !done(), Date() < end { spin(0.01) }
        return done()
    }
}
