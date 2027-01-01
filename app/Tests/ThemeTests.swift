import AppKit
import SwiftUI
import XCTest
@testable import LittleTorrent

// The accent color is pinned against the asset catalog source: components
// round-tripped through round(component * 255) catch any drift. Which
// appearance the system picks at draw time is environment-dependent, so the
// NSColor check proves resolution, not appearance selection.

final class ThemeTests: XCTestCase {

    private var catalogURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent(
                "../Assets.xcassets/AccentColor.colorset/Contents.json")
    }

    private func loadCatalog() throws -> [[String: Any]] {
        let data = try Data(contentsOf: catalogURL)
        let root = try JSONSerialization.jsonObject(
            with: data) as? [String: Any]
        let colors = root?["colors"] as? [[String: Any]]
        XCTAssertNotNil(colors, "catalog has no colors array")
        return colors ?? []
    }

    private func components(of entry: [String: Any])
        throws -> (red: Double, green: Double, blue: Double, alpha: Double,
                   colorSpace: String)
    {
        let color = try XCTUnwrap(
            entry["color"] as? [String: Any], "entry has no color")
        let colorSpace = try XCTUnwrap(
            color["color-space"] as? String, "color has no color-space")
        let components = try XCTUnwrap(
            color["components"] as? [String: Any], "color has no components")
        func component(_ key: String) throws -> Double {
            let raw = try XCTUnwrap(
                components[key] as? String, "components missing \(key)")
            let value = try XCTUnwrap(
                Double(raw), "component \(key) is not a number: \(raw)")
            return value
        }
        return (try component("red"), try component("green"),
                try component("blue"), try component("alpha"), colorSpace)
    }

    /// Light = the entry with no appearances key.
    private func splitAppearances(
        _ colors: [[String: Any]]
    ) throws -> (light: [String: Any], dark: [String: Any]) {
        let light = try XCTUnwrap(
            colors.first { $0["appearances"] == nil },
            "catalog has no Any (light) appearance entry")
        let dark = try XCTUnwrap(
            colors.first { entry in
                (entry["appearances"] as? [[String: Any]])?.contains {
                    ($0["appearance"] as? String) == "luminosity"
                        && ($0["value"] as? String) == "dark"
                } ?? false
            },
            "catalog has no dark appearance entry")
        return (light, dark)
    }

    // MARK: exact hex pin

    func testAccentCatalogPinsExactHex() throws {
        let colors = try loadCatalog()
        let (light, dark) = try splitAppearances(colors)

        // A component drifted by 1/510 changes the rounded byte.
        let lightCS = try components(of: light)
        XCTAssertEqual(lightCS.colorSpace, "srgb")
        XCTAssertEqual(Int((lightCS.red * 255).rounded()), 0x0E,
                       "light red must be #0E")
        XCTAssertEqual(Int((lightCS.green * 255).rounded()), 0x8F,
                       "light green must be #8F")
        XCTAssertEqual(Int((lightCS.blue * 255).rounded()), 0x7B,
                       "light blue must be #7B")
        XCTAssertEqual(lightCS.alpha, 1.0, "light alpha must be 1")

        let darkCS = try components(of: dark)
        XCTAssertEqual(darkCS.colorSpace, "srgb")
        XCTAssertEqual(Int((darkCS.red * 255).rounded()), 0x25,
                       "dark red must be #25")
        XCTAssertEqual(Int((darkCS.green * 255).rounded()), 0xC7,
                       "dark green must be #C7")
        XCTAssertEqual(Int((darkCS.blue * 255).rounded()), 0xA8,
                       "dark blue must be #A8")
        XCTAssertEqual(darkCS.alpha, 1.0, "dark alpha must be 1")

        // A catalog duplicating light into dark would pass the per-entry
        // checks above. Per-component because tuples aren't Equatable.
        XCTAssertFalse(
            lightCS.red == darkCS.red && lightCS.green == darkCS.green
                && lightCS.blue == darkCS.blue,
            "light and dark appearances must not be identical")
    }

    func testAccentColorNameMatchesTheCatalogSet() throws {
        XCTAssertEqual(Theme.accentColorName, "AccentColor")
        let setDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent(
                "../Assets.xcassets/\(Theme.accentColorName).colorset")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: setDir.path),
            "no colorset directory named \(Theme.accentColorName) beside "
            + "the app sources")
    }

    func testAccentColorResolvesAtRuntime() {
        XCTAssertNotNil(
            NSColor(named: Theme.accentColorName),
            "the compiled asset catalog does not resolve "
            + "'\(Theme.accentColorName)' — check the colorset name and "
            + "that Assets.xcassets is in the app target's resources")
    }

    // MARK: selected-row variants

    /// Resolves a SwiftUI color to its sRGB components through NSColor —
    /// the same round-trip the catalog pins use, for rendered colors.
    private func srgbComponents(of color: Color) throws
        -> (red: Double, green: Double, blue: Double)
    {
        let nsColor = try XCTUnwrap(
            NSColor(color).usingColorSpace(.sRGB),
            "color does not resolve to sRGB")
        return (nsColor.redComponent, nsColor.greenComponent,
                nsColor.blueComponent)
    }

    /// Rec. 709 relative luminance — the ordering the selected variants
    /// must satisfy against the dark selection background.
    private func luminance(
        _ c: (red: Double, green: Double, blue: Double)
    ) -> Double {
        0.2126 * c.red + 0.7152 * c.green + 0.0722 * c.blue
    }

    func testSelectedAccentPinsHexAndOutluminancesBothAppearances()
        throws
    {
        let selected = try srgbComponents(of: Theme.selectedAccent)
        XCTAssertEqual(Int((selected.red * 255).rounded()), 0x8A)
        XCTAssertEqual(Int((selected.green * 255).rounded()), 0xEF)
        XCTAssertEqual(Int((selected.blue * 255).rounded()), 0xE0)

        // The catalog appearances pinned by testAccentCatalogPinsExactHex.
        let lightAccent = (red: 0x0E / 255.0, green: 0x8F / 255.0,
                           blue: 0x7B / 255.0)
        let darkAccent = (red: 0x25 / 255.0, green: 0xC7 / 255.0,
                          blue: 0xA8 / 255.0)
        // "Clearly legible" means a margin, not a hair's breadth: 0.1
        // rec-709 luminance over BOTH appearances.
        XCTAssertGreaterThan(luminance(selected),
                             luminance(lightAccent) + 0.1,
                             "selected accent must carry a clear margin "
                             + "over the light appearance on the dark "
                             + "selection background")
        XCTAssertGreaterThan(luminance(selected),
                             luminance(darkAccent) + 0.1,
                             "selected accent must carry a clear margin "
                             + "over the dark appearance on the dark "
                             + "selection background")
    }

    func testSelectedGreenPinsHexAndOutluminancesSystemGreen() throws {
        let selected = try srgbComponents(of: Theme.selectedGreen)
        XCTAssertEqual(Int((selected.red * 255).rounded()), 0x4F)
        XCTAssertEqual(Int((selected.green * 255).rounded()), 0xE0)
        XCTAssertEqual(Int((selected.blue * 255).rounded()), 0x7F)

        let systemGreen = try srgbComponents(of: Color.green)
        XCTAssertGreaterThan(luminance(selected), luminance(systemGreen),
                             "selected green must be brighter than the "
                             + "system green on the dark selection "
                             + "background")
    }

    func testSelectedSecondaryPinsHexAndIsNearWhite() throws {
        let selected = try srgbComponents(of: Theme.selectedSecondary)
        XCTAssertEqual(Int((selected.red * 255).rounded()), 0xE6)
        XCTAssertEqual(Int((selected.green * 255).rounded()), 0xEB)
        XCTAssertEqual(Int((selected.blue * 255).rounded()), 0xF2)

        // `.secondary` is an adaptive semantic color — its resolved
        // luminance depends on the test process's effective appearance, so
        // it is not an honest comparison baseline. The dark selection fill
        // is darker than any appearance's secondary text, so pinning
        // near-white luminance (>= 0.8) is the stable, honest bar.
        XCTAssertGreaterThanOrEqual(luminance(selected), 0.8,
                                    "selected secondary must be near-white "
                                    + "to stay legible on the dark "
                                    + "selection background")
    }

    func testPillTintSelectedColorResolvesToTheSelectedVariants()
        throws
    {
        let accent = try srgbComponents(of: PillTint.accent.selectedColor)
        let selectedAccent = try srgbComponents(of: Theme.selectedAccent)
        XCTAssertEqual(accent.red, selectedAccent.red, accuracy: 1.0 / 255.0)
        XCTAssertEqual(accent.green, selectedAccent.green,
                       accuracy: 1.0 / 255.0)
        XCTAssertEqual(accent.blue, selectedAccent.blue,
                       accuracy: 1.0 / 255.0)

        let green = try srgbComponents(of: PillTint.green.selectedColor)
        let selectedGreen = try srgbComponents(of: Theme.selectedGreen)
        XCTAssertEqual(green.red, selectedGreen.red, accuracy: 1.0 / 255.0)
        XCTAssertEqual(green.green, selectedGreen.green,
                       accuracy: 1.0 / 255.0)
        XCTAssertEqual(green.blue, selectedGreen.blue,
                       accuracy: 1.0 / 255.0)

        let secondary = try srgbComponents(of: PillTint.secondary.selectedColor)
        let selectedSecondary = try srgbComponents(of: Theme.selectedSecondary)
        XCTAssertEqual(secondary.red, selectedSecondary.red,
                       accuracy: 1.0 / 255.0)
        XCTAssertEqual(secondary.green, selectedSecondary.green,
                       accuracy: 1.0 / 255.0)
        XCTAssertEqual(secondary.blue, selectedSecondary.blue,
                       accuracy: 1.0 / 255.0)
    }
}