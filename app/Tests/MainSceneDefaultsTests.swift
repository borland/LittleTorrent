import XCTest
@testable import LittleTorrent

// Pins the main scene's default window sizing (`MainSceneDefaults`) against
// the measured baseline — the constants AND the ×1.25 arithmetic, so a
// regression fails by name. The rendered width itself isn't testable here:
// SwiftUI sizes the window at scene creation and AppKit's frame autosave
// ("NSWindow Frame main") restores any saved frame over it, neither
// observable from an XCTest process. This is a constants-and-arithmetic
// pin, not an end-to-end one.

final class MainSceneDefaultsTests: XCTestCase {

    /// The measured baseline — the app's own persisted window frames
    /// ("NSWindow Frame main", the stale WindowGroup-era key, the
    /// Properties key) all recorded 900 × 450 before the change.
    private let measuredBaselineWidth: CGFloat = 900
    /// Same evidence; the change scopes to width, so height passes through.
    private let measuredBaselineHeight: CGFloat = 450

    func testDefaultWidthIsTheMeasuredBaselineTimesOnePointTwoFive() {
        // Pin the relationship, not just the number — editing the constant
        // fails this by name.
        XCTAssertEqual(MainSceneDefaults.width,
                       measuredBaselineWidth * 1.25,
                       "the default width must stay the measured baseline × 1.25")
        // The literal half is the mutation-sensitive one: if the constant
        // and the baseline here moved together, the arithmetic above would
        // still pass.
        XCTAssertEqual(MainSceneDefaults.width, 1125,
                       "the default width literal drifted from the recorded 900 × 1.25")
    }

    func testDefaultHeightPassesTheMeasuredDefaultThroughUnchanged() {
        XCTAssertEqual(MainSceneDefaults.height, measuredBaselineHeight,
                       "the default height must not change — the requirement scopes to width")
    }
}