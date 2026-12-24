// HostNotes.swift — why a stream is silent or slow, said once.

import Foundation
import MediaSession

/// Which of the PC's conditions a stream's windows have still to mention.
///
/// Once each for a stream, however often the session under it is restarted: a
/// PC with no speakers has none after every reconnect too. One that passes
/// before it was seen is not mentioned at all.
struct HostNotes: Equatable {
    /// What the PC says now.
    var conditions: HostConditions = []
    private var told: HostConditions = []

    /// The next to say, or nil. The sound first: that it is missing is noticed
    /// sooner than that the picture is slow.
    var next: HostConditions? {
        Self.inOrder.first { conditions.contains($0) && !told.contains($0) }
    }

    mutating func told(_ condition: HostConditions) { told.formUnion(condition) }

    static let inOrder: [HostConditions] = [.noSoundDevice, .softwareEncoder]

    /// The words for one condition: what is so, and what would help.
    static func text(for condition: HostConditions) -> String {
        condition == .noSoundDevice
            ? "The PC has no sound output it can use, so the stream is silent. Connect "
                + "headphones, speakers or a monitor with sound to the PC."
            : "The PC is encoding this stream on its processor, not its graphics card, so it "
                + "may be slow. A lower frame rate in SolStream's Settings can help."
    }
}
