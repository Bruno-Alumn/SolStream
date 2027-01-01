import AppKit
import CoreGraphics

/// What the hands at this Mac are doing right now: which mouse buttons and
/// keys are down and where the pointer is, as opposed to what an event said.
///
/// Everything that asks goes through here. In a test nobody is at the Mac:
/// nothing is held and the pointer is over nothing, unless the test says
/// otherwise where it asks. Somebody working on the Mac as the tests run
/// otherwise takes part in them: a click as a stream was about to be enlarged
/// put that off, as it should, and the test failed.
public enum HandsAtMac {
    /// XCTest is loaded into the test runner and never into the app; as in
    /// `TestRun` and `TokenStore`.
    private static let nobodyIsThere = NSClassFromString("XCTestCase") != nil

    /// As `NSEvent.pressedMouseButtons`: a bit for each button.
    public static var buttons: Int { nobodyIsThere ? 0 : NSEvent.pressedMouseButtons }

    static var modifiers: NSEvent.ModifierFlags { nobodyIsThere ? [] : NSEvent.modifierFlags }

    /// Whether the key with this macOS key code is down.
    static func isDown(key code: UInt16) -> Bool {
        !nobodyIsThere && CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(code))
    }

    /// In screen coordinates.
    static var pointer: NSPoint {
        nobodyIsThere ? NSPoint(x: -100_000, y: -100_000) : NSEvent.mouseLocation
    }
}
