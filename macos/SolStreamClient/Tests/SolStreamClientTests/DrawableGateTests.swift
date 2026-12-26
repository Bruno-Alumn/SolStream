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

    /// A stream on a display that is not there: what `MetalView` does with the
    /// gate, against a clock. `refresh` is how often the display shows the next
    /// picture handed to it, or nil once it is unplugged; the word of it comes
    /// a refresh later.
    private func play(rate: Double, seconds: Double, refresh: (Double) -> Double?)
        -> (shown: [(picture: Int, at: Double)], mostWaiting: Int, handedOver: [Double]) {
        var gate = DrawableGate(), kept: Int?
        var queue: [(id: Int, picture: Int)] = [], words: [(id: Int, at: Double)] = []
        var shown: [(Int, Double)] = [], handedOver: [Double] = [], most = 0
        var nextFrame = 0.0, nextRefresh = 0.0, picture = 0
        let step = 0.0005, count = Int(seconds * rate)
        for tick in 0..<Int((seconds + 1) / step) {
            let now = Double(tick) * step
            for word in words where word.at <= now { gate.shown(word.id) }
            words.removeAll { $0.at <= now }
            if now >= nextRefresh {
                let every = refresh(now)
                nextRefresh = now + (every ?? step)
                if let every, !queue.isEmpty {
                    let next = queue.removeFirst()
                    shown.append((next.picture, now))
                    words.append((next.id, now + every))
                }
            }
            if now >= nextFrame, picture < count {
                picture += 1
                kept = picture
                nextFrame += 1 / rate
            }
            if let drawn = kept, gate.isOpen(at: now) {
                kept = nil
                queue.append((gate.handOver(at: now), drawn))
                handedOver.append(now)
                // The layer has three, and a fourth waits for one of them.
                most = max(most, queue.count)
            }
        }
        return (shown, most, handedOver)
    }

    /// A display as fast as the stream shows all of it; one half as fast shows
    /// a picture at each refresh, none of them old, and the last one.
    func testEveryDisplayShowsAllThatItCan() {
        for (rate, hertz) in [(60.0, 60.0), (120, 120), (60, 120), (30, 60), (120, 60), (60, 59.94),
                              (60, 30), (60, 24)] {
            let played = play(rate: rate, seconds: 2) { _ in 1 / hertz }
            let name = "\(rate) on \(hertz) Hz"
            XCTAssertGreaterThanOrEqual(Double(played.shown.count), min(rate, hertz) * 2 * 0.97, name)
            XCTAssertEqual(played.shown.last?.picture, Int(rate * 2), "\(name): the last is never shown")
            XCTAssertLessThanOrEqual(played.mostWaiting, DrawableGate.limit, name)
            for (picture, at) in played.shown {
                XCTAssertLessThan(at - Double(picture - 1) / rate, 4 / hertz + 0.002,
                                  "\(name): picture \(picture) is old")
            }
        }
    }

    /// Moved from 120 Hz to 60 and back, and off a display that is unplugged:
    /// it never stops for good, and goes on with the newest.
    func testAStreamGoesOnWhereverItsWindowIsMoved() throws {
        let moved = play(rate: 120, seconds: 3) { $0 > 1 && $0 < 2 ? 1.0 / 60 : 1.0 / 120 }
        XCTAssertEqual(moved.shown.last?.picture, 360)
        XCTAssertGreaterThan(moved.shown.filter { $0.at > 2.1 && $0.at < 3 }.count, 100)

        // Nothing is ever shown again, nor said to be: three at a time are
        // handed over still, for the display the window is on by then.
        let gone = play(rate: 60, seconds: 2) { $0 < 1 ? 1.0 / 60 : nil }
        let after = gone.handedOver.filter { $0 > 1.2 && $0 < 2 }
        XCTAssertGreaterThan(after.count, 8)
        let gaps = zip(after, after.dropFirst()).map { $1 - $0 }
        XCTAssertLessThan(try XCTUnwrap(gaps.max()), DrawableGate.patience + 0.01)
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

    /// A window is whole points, so it is seldom a picture's size to the pixel:
    /// drawn at the window's then, or the text in it is blurred. Any further
    /// off, it is the layer that scales it.
    func testAPictureAPixelOffTheWindowIsDrawnAtTheWindowsSize() throws {
        for (picture, window) in [((61, 64), (62, 64)), ((61, 63), (62, 64)),
                                  ((63, 63), (66, 66)), ((64, 64), (64, 64))] {
            XCTAssertEqual(MetalView.drawnSize(CGSize(width: picture.0, height: picture.1),
                                               in: CGSize(width: window.0, height: window.1)),
                           CGSize(width: window.0, height: window.1))
        }
        // A smaller window would cut its last pixels off.
        for window in [(80, 64), (64, 32), (128, 128), (0, 0), (62, 62), (64, 63)] {
            XCTAssertEqual(MetalView.drawnSize(CGSize(width: 64, height: 64),
                                               in: CGSize(width: window.0, height: window.1)),
                           CGSize(width: 64, height: 64))
        }
        let view = MetalView(frame: .zero)
        view.setFrameSize(view.convertFromBacking(NSSize(width: 62, height: 64)))
        view.setStatus("Connecting")
        view.sourceRect = CGRect(x: 1, y: 0, width: 61, height: 63)
        view.displayFrame(try frame())
        XCTAssertTrue(spin(until: { !view.isShowingStatus }))
        XCTAssertEqual((view.layer as? CAMetalLayer)?.drawableSize,
                       CGSize(width: 62, height: 64))
        XCTAssertEqual(view.sizeDrawingUnscaled(CGSize(width: 61, height: 63)),
                       CGSize(width: 62, height: 64))
        XCTAssertNil(view.sizeDrawingUnscaled(CGSize(width: 63, height: 64)))
        XCTAssertNil(view.sizeDrawingUnscaled(CGSize(width: 40, height: 40)))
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
