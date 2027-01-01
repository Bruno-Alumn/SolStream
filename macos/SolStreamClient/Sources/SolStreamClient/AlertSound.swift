import AppKit
import SolStreamLogging

extension NSSound {
    /// The Mac's alert sound. A test makes none: somebody is at that Mac.
    static func alert() {
        if !TestRun.isOn { beep() }
    }
}
