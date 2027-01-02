import AppKit
import XCTest
@testable import InputCapture
import MediaSession

/// A trackpad pinch reaches the PC as Ctrl and the wheel, in whole notches.
final class PinchZoomTests: XCTestCase {
    private enum Event: Equatable {
        case key(UInt16, Bool)
        case scrollV(Int)
    }

    private func decode(_ data: Data) -> Event? {
        let bytes = [UInt8](data)
        guard bytes.count >= 2, let kind = SMTInput.Kind(rawValue: bytes[0]) else { return nil }
        let body = Array(bytes.dropFirst(2))
        switch kind {
        case .key where body.count >= 3:
            return .key(UInt16(body[0]) << 8 | UInt16(body[1]), body[2] != 0)
        case .scrollV where body.count >= 2:
            return .scrollV(Int(Int16(bitPattern: UInt16(body[0]) << 8 | UInt16(body[1]))))
        default:
            return nil
        }
    }

    func testAPinchIsWholeNotchesWithTheRestCarried() {
        // 0.12 of magnification is one notch.
        let first = InputCapture.pinchUnits(magnification: 0.12, residual: 0)
        XCTAssertEqual(first.units, 120)
        XCTAssertEqual(first.residual, 0, accuracy: 0.0001)

        // Less than a notch sends nothing, and is not lost.
        let small = InputCapture.pinchUnits(magnification: 0.05, residual: 0)
        XCTAssertEqual(small.units, 0)
        let next = InputCapture.pinchUnits(magnification: 0.08, residual: small.residual)
        XCTAssertEqual(next.units, 120)
        XCTAssertEqual(next.residual, 10, accuracy: 0.0001)
    }

    func testPinchingInIsTheWheelTowardsTheUser() {
        let out = InputCapture.pinchUnits(magnification: -0.25, residual: 0)
        XCTAssertEqual(out.units, -240)
        XCTAssertEqual(out.residual, -10, accuracy: 0.0001)
    }

    func testAPinchToTwiceTheSizeIsAboutEightNotches() {
        XCTAssertEqual(InputCapture.pinchUnits(magnification: 1, residual: 0).units, 960)
    }

    /// Turning round mid-pinch starts the other way from nothing.
    func testTurningRoundDropsWhatWasCarried() {
        let out = InputCapture.pinchUnits(magnification: -0.12, residual: 110)
        XCTAssertEqual(out.units, -120)
        XCTAssertEqual(out.residual, 0, accuracy: 0.0001)
    }

    /// A pinch syncs stuck modifiers (releasing Alt before Ctrl+Wheel), keeps
    /// a physically held ⌘/⌃ down instead of releasing it, and settles active
    /// IME composition before sending synthetic Ctrl.
    func testPinchSyncsModifiersAndSettlesComposition() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        window.contentView = view

        let capture = InputCapture()
        capture.attach(to: view)
        capture.enableCapture()
        defer { capture.disableCapture() }
        var events: [Event] = []
        capture.onInput = { [weak self] data in
            if let decoded = self?.decode(data) { events.append(decoded) }
        }
        capture.modifierFlagsNow = { [] }

        let vkLControl: UInt16 = 0xA2
        let vkLMenu: UInt16 = 0xA4

        // 1. Stuck Option in lastDeviceFlags must be released before Ctrl+Wheel.
        let altDown = try XCTUnwrap(NSEvent.keyEvent(
            with: .flagsChanged, location: .zero,
            modifierFlags: NSEvent.ModifierFlags(rawValue: 0x0008_0000 | 0x0000_0020),
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 0x3A))
        capture.handleKeyEvent(altDown)
        events.removeAll()

        capture.sendPinch(magnification: 0.12, phase: .began, modifierFlags: [])
        let altRelease = try XCTUnwrap(events.firstIndex(of: .key(vkLMenu, false)),
                                       "stuck Alt was not released: \(events)")
        let ctrlDown = try XCTUnwrap(events.firstIndex(of: .key(vkLControl, true)),
                                     "Ctrl down missing: \(events)")
        let scroll = try XCTUnwrap(events.firstIndex(of: .scrollV(120)),
                                   "scroll missing: \(events)")
        let ctrlUp = try XCTUnwrap(events.firstIndex(of: .key(vkLControl, false)),
                                   "Ctrl up missing: \(events)")
        XCTAssertLessThan(altRelease, ctrlDown)
        XCTAssertLessThan(ctrlDown, scroll)
        XCTAssertLessThan(scroll, ctrlUp)

        // 2. Physically held ⌘ without prior flagsChanged must stay held (no Ctrl UP).
        events.removeAll()
        let cmdFlags = NSEvent.ModifierFlags(rawValue: 0x0010_0000 | 0x0000_0008)
        capture.modifierFlagsNow = { cmdFlags }
        capture.sendPinch(magnification: 0.12, phase: .began, modifierFlags: cmdFlags)
        XCTAssertTrue(events.contains(.key(vkLControl, true)), "held ⌘ synced Ctrl down: \(events)")
        XCTAssertTrue(events.contains(.scrollV(120)), "scroll emitted: \(events)")
        XCTAssertFalse(events.contains(.key(vkLControl, false)),
                       "pinch released physically held ⌘/Ctrl: \(events)")

        // 3. Active IME composition is settled before Ctrl+Wheel.
        let imeCapture = InputCapture()
        var order: [String] = []
        imeCapture.onInput = { [weak self] data in
            guard let decoded = self?.decode(data) else { return }
            switch decoded {
            case .key(vkLControl, true): order.append("ctrlDown")
            case .scrollV: order.append("scroll")
            default: break
            }
        }
        imeCapture.modifierFlagsNow = { [] }
        imeCapture.inputMethodComposing = { true }
        imeCapture.inputMethodIsSelected = { true }
        imeCapture.settlesComposition = { order.append("settle") }
        imeCapture.sendPinch(magnification: 0.12, phase: .began, modifierFlags: [])
        XCTAssertEqual(order, ["settle", "ctrlDown", "scroll"])
    }
}
