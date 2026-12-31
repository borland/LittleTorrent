import XCTest
@testable import LittleTorrent

// Constants-and-arithmetic pin, not end-to-end: SwiftUI sizes the window at
// scene creation and AppKit's frame autosave restores any saved frame over
// it, neither observable from an XCTest process.

final class MainSceneDefaultsTests: XCTestCase {

    /// The app's persisted window frames all recorded 900 × 450 before the
    /// change.
    private let measuredBaselineWidth: CGFloat = 900
    /// The change scopes to width, so height passes through.
    private let measuredBaselineHeight: CGFloat = 450

    func testDefaultWidthIsTheMeasuredBaselineTimesOnePointTwoFive() {
        XCTAssertEqual(MainSceneDefaults.width,
                       measuredBaselineWidth * 1.25,
                       "the default width must stay the measured baseline × 1.25")
        // The literal half: if the constant and the baseline here moved
        // together, the arithmetic above would still pass.
        XCTAssertEqual(MainSceneDefaults.width, 1125,
                       "the default width literal drifted from the recorded 900 × 1.25")
    }

    func testDefaultHeightPassesTheMeasuredDefaultThroughUnchanged() {
        XCTAssertEqual(MainSceneDefaults.height, measuredBaselineHeight,
                       "the default height must not change — the requirement scopes to width")
    }
}