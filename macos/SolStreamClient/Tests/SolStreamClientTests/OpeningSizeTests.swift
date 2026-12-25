import XCTest
@testable import SolStreamClient

/// What size a streamed window opens at.
///
/// The rule used to be "the application's size, clamped to the screen", and the
/// clamp was the bug: an application maximised on the PC — and one parked on a
/// 3600x2338 virtual display usually is — opened edge to edge on the Mac, which
/// reads as full screen rather than as a window.
final class OpeningSizeTests: XCTestCase {
    /// A 14" MacBook's visible frame, in points, menu bar already subtracted.
    private let visible = CGSize(width: 1512, height: 945)

    func testAWindowMaximisedOnTheVirtualDisplayDoesNotFillTheScreen() {
        let size = AppWindow.openingSize(hostPixels: CGSize(width: 3600, height: 2338),
                                         scale: 2, visible: visible)
        XCTAssertLessThan(size.width, visible.width)
        XCTAssertLessThan(size.height, visible.height)
        // And by a visible margin, not a rounding error: the point is that the
        // desktop is still there around it.
        XCTAssertLessThanOrEqual(size.width, visible.width * 0.75)
        XCTAssertLessThanOrEqual(size.height, visible.height * 0.75)
    }

    func testShrinkingKeepsTheApplicationsProportions() {
        let host = CGSize(width: 3600, height: 2338)
        let size = AppWindow.openingSize(hostPixels: host, scale: 2, visible: visible)
        XCTAssertEqual(size.width / size.height, host.width / host.height, accuracy: 0.01)
    }

    /// The old behaviour was right for anything that fits, and stays right.
    func testAnApplicationThatAlreadyFitsOpensAtItsOwnSize() {
        // Character Map: 940x761 host pixels on a 2x display.
        let size = AppWindow.openingSize(hostPixels: CGSize(width: 940, height: 761),
                                         scale: 2, visible: visible)
        XCTAssertEqual(size.width, 470, accuracy: 1)
        XCTAssertEqual(size.height, 381, accuracy: 1)
    }

    /// Only ever smaller. Stretching a small application up to a "nicer" size
    /// would be worse than whatever size it chose for itself.
    func testASmallApplicationIsNeverGrown() {
        let size = AppWindow.openingSize(hostPixels: CGSize(width: 400, height: 300),
                                         scale: 2, visible: visible)
        XCTAssertEqual(size.width, 200, accuracy: 1)
        XCTAssertEqual(size.height, 150, accuracy: 1)
    }

    /// The host has not said how big the window is yet, so the caller passes the
    /// whole tile — or nothing at all. Neither may produce a zero-sized window.
    func testNoHostSizeYetFallsBackToTheOpeningFraction() {
        let size = AppWindow.openingSize(hostPixels: .zero, scale: 2, visible: visible)
        XCTAssertEqual(size.width, visible.width * AppWindow.openingScreenFraction, accuracy: 1)
        XCTAssertEqual(size.height, visible.height * AppWindow.openingScreenFraction, accuracy: 1)
    }

    func testANonsenseScaleDoesNotProduceAnEmptyWindow() {
        let size = AppWindow.openingSize(hostPixels: CGSize(width: 1920, height: 1080),
                                         scale: 0, visible: visible)
        XCTAssertGreaterThan(size.width, 0)
        XCTAssertGreaterThan(size.height, 0)
    }

    /// A 1x display is a real configuration, and the scale is read from the
    /// screen rather than assumed to be 2 for exactly this reason.
    ///
    /// Sized to fit under the cap at BOTH scales, or the 1x case is capped, the
    /// 2x case is not, and the factor of two between them disappears — which is
    /// the shrink working, not the scale being ignored.
    func testTheBackingScaleIsHonoured() {
        let host = CGSize(width: 800, height: 600)
        let onePoint = AppWindow.openingSize(hostPixels: host, scale: 1, visible: visible)
        let twoPoint = AppWindow.openingSize(hostPixels: host, scale: 2, visible: visible)
        XCTAssertEqual(onePoint.width, 800, accuracy: 1)
        XCTAssertEqual(twoPoint.width * 2, onePoint.width, accuracy: 1)
    }
}

/// A display bigger than the encoder takes is scaled into the canvas, and
/// the crop follows it there; at the usual size nothing changes.
final class CanvasCropTests: XCTestCase {
    func testTheCropIsTakenInTheCanvasPixels() {
        let tile = CGRect(x: 2560, y: 0, width: 2560, height: 1440)
        let scaled = AppWindow.canvasRect(tile, display: CGSize(width: 5120, height: 1440),
                                          canvas: CGSize(width: 4096, height: 1440))
        XCTAssertEqual(scaled, CGRect(x: 2048, y: 0, width: 2048, height: 1440))
        let same = AppWindow.canvasRect(tile, display: CGSize(width: 5120, height: 2880),
                                        canvas: CGSize(width: 5120, height: 2880))
        XCTAssertEqual(same, tile)
    }

    /// Clamped to the encoder, a canvas keeps the display's shape, so a crop
    /// of it is the shape of its window.
    func testTheEncoderClampKeepsTheShape() {
        let wide = AppDelegate.clampedToEncoder(width: 5120, height: 1440)
        XCTAssertEqual(wide.width, 4096)
        XCTAssertEqual(wide.height, 1152)
        let fiveK = AppDelegate.clampedToEncoder(width: 5120, height: 2880)
        XCTAssertEqual(fiveK.width, 4096)
        XCTAssertEqual(fiveK.height, 2304)
        let usual = AppDelegate.clampedToEncoder(width: 3024, height: 1964)
        XCTAssertEqual(usual.width, 3024)
        XCTAssertEqual(usual.height, 1964)
    }

    // MARK: - Pixels a point

    /// Windows is at 200% on the virtual display whatever Mac connects: one
    /// pixel a point on a screen that is not Retina drew everything twice as
    /// large, in a quarter of the room.
    func testAScreenThatIsNotRetinaShowsTheSameSize() {
        XCTAssertEqual(AppWindow.pixelsPerPoint(backing: 2, isVirtual: true), 2)
        XCTAssertEqual(AppWindow.pixelsPerPoint(backing: 1, isVirtual: true), 2)
        // A real monitor's scaling is its owner's.
        XCTAssertEqual(AppWindow.pixelsPerPoint(backing: 1, isVirtual: false), 1)
        XCTAssertEqual(AppWindow.pixelsPerPoint(backing: 2, isVirtual: false), 2)
    }

    /// Zoomed or in full screen on a screen the PC's display can't cover: the
    /// picture is enlarged to fill it, in its own shape.
    func testAWindowLargerThanThePCsDisplayIsFilled() {
        let display = CGSize(width: 3600, height: 2338)
        let screen = CGSize(width: 2560, height: 1440)
        let scale = AppWindow.fittedScale(2, size: screen, room: display, fills: true)
        XCTAssertEqual(scale, 3600.0 / 2560, accuracy: 0.0001)
        let asked = AppWindow.request(size: CGSize(width: (screen.width * scale).rounded(),
                                                   height: (screen.height * scale).rounded()),
                                      at: .zero, within: CGRect(origin: .zero, size: display))
        XCTAssertEqual(asked?.size, CGSize(width: 3600, height: 2025))
        // What comes back is the window's own size again: nothing snaps.
        XCTAssertEqual(try XCTUnwrap(asked).width / scale, screen.width, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(asked).height / scale, screen.height, accuracy: 0.5)
    }

    /// An application that sizes in steps takes a little less than was asked,
    /// and the window follows it. It shrank again at every answer after.
    func testAFilledWindowStopsShrinkingOnceItFits() {
        let room = CGSize(width: 3840, height: 2160)
        var size = CGSize(width: 2400, height: 1400)
        var kept: AppWindow.KeptScale?
        var sizes: [CGSize] = []
        for _ in 0..<5 {
            let scale = kept?.held(full: 2, size: size, room: room)
                ?? AppWindow.fittedScale(2, size: size, room: room, fills: true)
            let taken = CGSize(width: (size.width * scale / 50).rounded(.down) * 50,
                               height: (size.height * scale / 50).rounded(.down) * 50)
            size = AppWindow.points(for: taken, scale: scale)
            kept = .init(scale: scale, full: 2, size: size, room: room)
            sizes.append(size)
        }
        XCTAssertGreaterThan(sizes[0].height, 1360)
        for later in sizes.dropFirst() {
            XCTAssertEqual(later.width, sizes[0].width, accuracy: 1)
            XCTAssertEqual(later.height, sizes[0].height, accuracy: 1)
        }
        XCTAssertEqual(AppWindow.points(for: CGSize(width: 1601, height: 1200), scale: 2),
                       CGSize(width: 801, height: 600), "as ever, not enlarged")
        // Resized, moved to another screen, or with other room: worked out anew.
        XCTAssertNil(kept?.held(full: 2, size: CGSize(width: 2000, height: 1400), room: room))
        XCTAssertNil(kept?.held(full: 1, size: size, room: room))
        XCTAssertNil(kept?.held(full: 2, size: size, room: CGSize(width: 3840, height: 2000)))
    }

    /// Up to the display's size, and beside other windows, nothing changes.
    func testAWindowThatFitsKeepsItsScale() {
        let display = CGSize(width: 3600, height: 2338)
        XCTAssertEqual(AppWindow.fittedScale(2, size: CGSize(width: 1800, height: 1169),
                                             room: display, fills: true), 2)
        XCTAssertEqual(AppWindow.fittedScale(2, size: CGSize(width: 900, height: 700),
                                             room: display, fills: true), 2)
        XCTAssertEqual(AppWindow.fittedScale(2, size: CGSize(width: 2560, height: 1440),
                                             room: display, fills: false), 2)
        XCTAssertEqual(AppWindow.fittedScale(2, size: .zero, room: display, fills: true), 2)
    }
}
