import XCTest
@testable import LittleTorrent

// Enhancement (user request, 2026-12-27): "Set the default initial window
// width to about 25% larger than whatever it is." The seam pinned here is
// the main scene's sizing CONSTANTS (`MainSceneDefaults` in
// LittleTorrentApp.swift) and their arithmetic relationship to the
// MEASURED baseline — the same "pin the constant AND its derivation"
// discipline TorrentColumnWidthsTests applies to the column defaults.
//
// HONEST SCOPE (what is NOT testable here, stated rather than papered
// over): the RENDERED default width and the frame-restoration override
// are platform behaviors — SwiftUI sizes the window at scene creation and
// AppKit's frame autosave ("NSWindow Frame main") restores any saved frame
// over it. Neither is observable from an XCTest process (no scene exists
// under test; TCC blocks UI scripting/screenshots for agents). The
// structural proof chain lives in MainSceneDefaults' doc comment: the
// measured 900 × 450 baseline (the app's OWN persisted autosave frames —
// three independent never-resized windows at 900 × 450, plus the Settings
// window's 460 key as the positive control that the keys track real
// content-driven sizes) and the SDK's `.defaultSize(width:height:)`
// (macOS 13+, verified in the SwiftUI swiftinterface). What IS pinned
// below: the constants, the ×1.25 arithmetic against the measured
// baseline, and the unchanged height — a regression here fails by name.

final class MainSceneDefaultsTests: XCTestCase {

    /// The MEASURED baseline width (pt) — the app's own persisted window
    /// frames before the change: "NSWindow Frame main", the stale
    /// WindowGroup-era key, and the Properties key ALL recorded 900 × 450
    /// (`defaults read com.littorrent.LittleTorrent`, 2026-12-27; full
    /// record in MainSceneDefaults' doc comment).
    private let measuredBaselineWidth: CGFloat = 900
    /// The measured baseline height (pt) — same evidence; the requirement
    /// scopes to WIDTH, so the default height passes through unchanged.
    private let measuredBaselineHeight: CGFloat = 450

    func testDefaultWidthIsTheMeasuredBaselineTimesOnePointTwoFive() {
        // The arithmetic itself: 900 × 1.25 = 1125. If anyone edits the
        // constant, this fails by name and the derivation comment has to
        // be re-justified — the point of pinning the RELATIONSHIP, not
        // just the number.
        XCTAssertEqual(MainSceneDefaults.width,
                       measuredBaselineWidth * 1.25,
                       "the default width must stay the measured baseline × 1.25")
        // And the literal, so a baseline that is EDITED IN THIS TEST
        // cannot silently ride along with an edited constant: the
        // arithmetic half above would still pass if both moved together,
        // this half is the mutation-sensitive one.
        XCTAssertEqual(MainSceneDefaults.width, 1125,
                       "the default width literal drifted from the recorded 900 × 1.25")
    }

    func testDefaultHeightPassesTheMeasuredDefaultThroughUnchanged() {
        // The requirement scopes to width ("the default initial window
        // width"); `.defaultSize(width:height:)` takes both dimensions,
        // so the height carries the measured default forward untouched.
        XCTAssertEqual(MainSceneDefaults.height, measuredBaselineHeight,
                       "the default height must not change — the requirement scopes to width")
    }
}