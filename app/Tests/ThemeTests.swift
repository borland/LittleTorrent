import AppKit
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
}