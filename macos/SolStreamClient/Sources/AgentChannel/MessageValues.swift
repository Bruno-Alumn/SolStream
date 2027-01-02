import CoreGraphics

/// What the PC says in a message, as something the Mac can show.
extension [String: Any] {
    /// A place or a length on the PC's desktop. Nil when it is missing, or more
    /// than any desktop has: a host gone wrong can send any number, and one too
    /// large stopped the app where it was added to another or made an `Int`.
    func pixels(_ key: String) -> Int? {
        guard let value = self[key] as? Int, (-1_000_000...1_000_000).contains(value) else { return nil }
        return value
    }

    /// Where a window is. One laid out from right to left, as on a Hebrew or an
    /// Arabic Windows, comes with its right edge as `x` and a width below zero.
    var place: CGRect? {
        guard let x = pixels("x"), let y = pixels("y"),
              let width = pixels("w"), let height = pixels("h") else { return nil }
        return CGRect(x: x, y: y, width: width, height: height).standardized
    }

    /// A title or a name, on one line. A window's title may hold line breaks,
    /// and in the app list they pushed the rest out of its row.
    func line(_ key: String) -> String? {
        (self[key] as? String)?.split(whereSeparator: \.isNewline).joined(separator: " ")
    }
}
