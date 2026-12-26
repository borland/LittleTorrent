import AppKit
import XCTest
@testable import LittleTorrent

// Minor Aesthetics (improvements.md 2026-12-27): the brand accent color —
// light #0E8F7B, dark #25C7A8 — pinned EXACTLY against the asset catalog
// (app/Assets.xcassets/AccentColor.colorset/Contents.json), not
// approximated: each appearance's sRGB components are read from the
// catalog source and round-tripped through the byte values
// (round(component * 255) == the exact hex byte). A hand-edited or
// "close enough" component fails here.
//
// The runtime-resolution test is the positive control for the silent
// failure mode of a string-based catalog lookup: hosted XCTest runs inside
// the app process, so `NSColor(named:)` non-nil proves the compiled
// catalog (Assets.car) actually carries the set under
// `Theme.accentColorName` — a rename drift between Theme.swift and the
// colorset directory fails here, not silently as a fallback color at
// runtime.
//
// LIMITATION (documented, not papered over): which appearance the system
// picks at draw time is environment-dependent (the host's current
// appearance), so the per-appearance COMPONENTS are pinned against the
// catalog SOURCE (deterministic) rather than through NSColor; the
// NSColor check proves resolution, not appearance selection. Rendered
// appearance under light/dark mode is a user-eyeball residual.

final class ThemeTests: XCTestCase {

    // MARK: Catalog location + parsing helpers

    /// The colorset's Contents.json, located relative to THIS test file's
    /// source path (app/Tests/ -> app/Assets.xcassets/...). The test runs
    /// from the repo checkout (the house workflow — the xcodeproj is
    /// generated in-place), so the source tree is the addressable truth.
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

    /// The sRGB components of one colors-array entry, as parsed strings.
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

    /// Splits the catalog's entries into the light (no appearances key)
    /// and dark (luminosity/dark appearance) ones — the Any + Dark pair
    /// the requirement names.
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

    // MARK: The exact hex pin

    func testAccentCatalogPinsExactHex() throws {
        let colors = try loadCatalog()
        let (light, dark) = try splitAppearances(colors)

        // Light: #0E8F7B -> R 0x0E=14, G 0x8F=143, B 0x7B=123. The
        // round-trip through the BYTE values is the exactness pin: a
        // component drifted by even 1/510 changes the rounded byte.
        let lightCS = try components(of: light)
        XCTAssertEqual(lightCS.colorSpace, "srgb")
        XCTAssertEqual(Int((lightCS.red * 255).rounded()), 0x0E,
                       "light red must be #0E")
        XCTAssertEqual(Int((lightCS.green * 255).rounded()), 0x8F,
                       "light green must be #8F")
        XCTAssertEqual(Int((lightCS.blue * 255).rounded()), 0x7B,
                       "light blue must be #7B")
        XCTAssertEqual(lightCS.alpha, 1.0, "light alpha must be 1")

        // Dark: #25C7A8 -> R 0x25=37, G 0xC7=199, B 0xA8=168.
        let darkCS = try components(of: dark)
        XCTAssertEqual(darkCS.colorSpace, "srgb")
        XCTAssertEqual(Int((darkCS.red * 255).rounded()), 0x25,
                       "dark red must be #25")
        XCTAssertEqual(Int((darkCS.green * 255).rounded()), 0xC7,
                       "dark green must be #C7")
        XCTAssertEqual(Int((darkCS.blue * 255).rounded()), 0xA8,
                       "dark blue must be #A8")
        XCTAssertEqual(darkCS.alpha, 1.0, "dark alpha must be 1")

        // The two appearances must DIFFER — a catalog that darkened only
        // one (or duplicated light into dark) would pass the per-entry
        // checks above but not serve the requirement. (Per-component:
        // tuples do not conform to Equatable, so no tuple comparison.)
        XCTAssertFalse(
            lightCS.red == darkCS.red && lightCS.green == darkCS.green
                && lightCS.blue == darkCS.blue,
            "light and dark appearances must not be identical")
    }

    // MARK: The name contract + runtime resolution

    func testAccentColorNameMatchesTheCatalogSet() throws {
        // Theme.accentColorName is the single string the scene tint and
        // the downloading pill resolve through — pin it, and pin that the
        // catalog set's directory carries that exact name (a rename drift
        // between Theme.swift and the colorset fails here).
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
        // Positive control against the silent-failure mode of a
        // string-based catalog lookup: hosted XCTest runs INSIDE the app
        // process, so a non-nil NSColor proves the compiled catalog
        // carries the set (nil would mean the scene tint and the
        // downloading pill silently render a fallback color).
        XCTAssertNotNil(
            NSColor(named: Theme.accentColorName),
            "the compiled asset catalog does not resolve "
            + "'\(Theme.accentColorName)' — check the colorset name and "
            + "that Assets.xcassets is in the app target's resources")
    }
}