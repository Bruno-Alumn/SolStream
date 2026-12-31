import AppKit
import XCTest
@testable import DesignSystem

/// The contrast the design doc promises, held by the colours themselves.
final class ContrastTests: XCTestCase {
    private func luminance(_ colour: NSColor, _ appearance: NSAppearance) throws -> Double {
        let resolved = try XCTUnwrap(NSColor(cgColor: DS.resolved(colour, in: appearance))?
            .usingColorSpace(.sRGB))
        func linear(_ value: CGFloat) -> Double {
            let value = Double(value)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(resolved.redComponent) + 0.7152 * linear(resolved.greenComponent)
            + 0.0722 * linear(resolved.blueComponent)
    }

    func testTextReadsOnTheGroundsItIsUsedOn() throws {
        let pairs: [(String, NSColor, [(String, NSColor)], Double)] = [
            ("text", DS.text, [("ground", DS.ground), ("surface", DS.surface)], 14),
            ("textSecondary", DS.textSecondary,
             [("ground", DS.ground), ("surface", DS.surface), ("raised", DS.raised)], 7),
            ("textMuted", DS.textMuted, [("ground", DS.ground), ("surface", DS.surface)], 4.5),
            ("danger", DS.danger, [("ground", DS.ground), ("surface", DS.surface),
                                   ("raised", DS.raised), ("accentTint", DS.accentTint)], 4.5),
            ("onAccent", DS.onAccent, [("accent", DS.accent)], 4.5),
            ("accentInk", DS.accentInk, [("ground", DS.ground), ("raised", DS.raised)], 4.5),
            ("accentTintInk", DS.accentTintInk, [("accentTint", DS.accentTint)], 4.5),
        ]
        for name in [NSAppearance.Name.darkAqua, .aqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            for (ink, colour, grounds, least) in pairs {
                for (ground, fill) in grounds {
                    let a = try luminance(colour, appearance), b = try luminance(fill, appearance)
                    let ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
                    XCTAssertGreaterThanOrEqual(ratio, least,
                                                "\(ink) on \(ground), \(name.rawValue)")
                }
            }
        }
    }

    /// What Increase Contrast is turned on for: lines that can be seen, and
    /// no text that is hard to read.
    func testIncreaseContrastStrengthensLinesAndQuietText() throws {
        DS.showsContrast = true
        defer { DS.showsContrast = false }
        let least: [(String, NSColor, Double)] = [
            ("hairline", DS.hairline, 3), ("edge", DS.edge, 3), ("textMuted", DS.textMuted, 7),
            ("textFaint", DS.textFaint, 4.5), ("textSecondary", DS.textSecondary, 7),
        ]
        for name in [NSAppearance.Name.darkAqua, .aqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            let words = try luminance(DS.text, appearance)
            // Fills that words or a glyph lie on, as they show it without it.
            for (fill, colour, least) in [("pressed", DS.pressed, 7.0), ("disc", DS.disc, 7),
                                          ("discPressed", DS.discPressed, 5)] {
                let held = try luminance(colour, appearance)
                XCTAssertGreaterThanOrEqual((max(words, held) + 0.05) / (min(words, held) + 0.05),
                                            least, "text on \(fill), \(name.rawValue)")
            }
            for (ink, colour, least) in least {
                for (ground, fill) in [("ground", DS.ground), ("surface", DS.surface)] {
                    let a = try luminance(colour, appearance), b = try luminance(fill, appearance)
                    XCTAssertGreaterThanOrEqual((max(a, b) + 0.05) / (min(a, b) + 0.05), least,
                                                "\(ink) on \(ground), \(name.rawValue)")
                }
            }
        }
    }

    /// The host's window is drawn from its own copy of the same colours.
    func testTheHostHasTheSameColours() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        let theme = try String(contentsOf: root.appendingPathComponent(
            "windows/SolStreamAgent/host_theme.h"), encoding: .utf8)
        let light = try XCTUnwrap(theme.range(of: "inline Palette LightPalette()"))
        let tokens: [(String, NSColor)] = [
            ("ground", DS.ground), ("surface", DS.surface), ("raised", DS.raised),
            ("hairline", DS.hairline), ("edge", DS.edge), ("text", DS.text),
            ("textSecondary", DS.textSecondary), ("textMuted", DS.textMuted),
            ("textFaint", DS.textFaint), ("accent", DS.accent),
            ("accentHover", DS.accentHover), ("accentPressed", DS.accentPressed),
            ("onAccent", DS.onAccent), ("accentInk", DS.accentInk),
            ("accentTint", DS.accentTint), ("accentTintInk", DS.accentTintInk),
            ("live", DS.live), ("danger", DS.danger),
        ]
        for (name, part) in [(NSAppearance.Name.darkAqua, theme[..<light.lowerBound]),
                             (.aqua, theme[light.lowerBound...])] {
            let appearance = try XCTUnwrap(NSAppearance(named: name))
            for (token, colour) in tokens {
                let c = try XCTUnwrap(NSColor(cgColor: DS.resolved(colour, in: appearance))?
                    .usingColorSpace(.sRGB))
                let hex = String(format: "%02X%02X%02X", Int((c.redComponent * 255).rounded()),
                                 Int((c.greenComponent * 255).rounded()),
                                 Int((c.blueComponent * 255).rounded()))
                XCTAssertTrue(part.contains("p.\(token) = Hex(0x\(hex));"),
                              "\(token) is \(hex) here, \(name.rawValue)")
            }
        }
    }
}
