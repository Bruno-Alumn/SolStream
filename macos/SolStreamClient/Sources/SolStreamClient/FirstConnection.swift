// FirstConnection.swift — what the picker does about a PC that has not
// answered yet: when to say so, and when to try again.

import Foundation

enum FirstConnection {
    /// How long the picker spins before it says that nothing has come. Past
    /// the connection's own ten seconds, which name what went wrong when they
    /// end; this is for a try that neither fails nor is answered. A firewall
    /// on this Mac that has yet to be told what to do -- LuLu, Little Snitch
    /// -- holds one so, and one that takes a connection and passes nothing on
    /// looks the same.
    static let quietAfter: TimeInterval = 15

    static func quiet(_ pc: String) -> String {
        "No answer from \(pc) yet. If this Mac has a firewall such as LuLu or Little Snitch, "
            + "allow SolStream in it. Otherwise check SolStream is open on the PC."
    }

    /// How long after the `failures`th failure in a row to try again. Often
    /// at first, for somebody doing what the failure said to -- opening
    /// SolStream, signing in -- and seldom once a minute of that has passed.
    static func retryAfter(failures: Int) -> TimeInterval {
        failures <= 12 ? 5 : 30
    }
}
