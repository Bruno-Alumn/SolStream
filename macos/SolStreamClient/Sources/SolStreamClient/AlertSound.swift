import AppKit
import SolStreamLogging

extension NSSound {
    /// The Mac's alert sound. A test makes none where somebody is at the Mac.
    static func alert() {
        if TestRun.mayUseTheMac { beep() }
    }
}
