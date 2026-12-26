import AppKit
import XCTest
@testable import LittleTorrent

// UI bug fix (improvements.md, 2026-12-27): "The list column headers aren't
// resizeable and they aren't sized correctly" — the two named symptoms are
// the acceptance criteria, pinned here as ARITHMETIC against font metrics
// MEASURED ON THIS HOST (the probe is the positive control, the same
// discipline StatusPillTests applies to symbol availability):
//  - "Downloading" truncated to "Downloadi…" at the old 96 pt Status column:
//    the pill needs the text (78.53 pt at the 13 pt system font) + the SF
//    Symbol (13 pt for arrow.down.circle.fill; the widest pill symbol,
//    internaldrive.fill, 16 pt) + the Label's icon/title spacing (8 pt
//    budgeted) ≈ 102.5 pt.
//  - "100%" wrapped its "%" to a second line: "100.0%" in monospaced digits
//    at 13 pt measures 48.19 pt — OVER the old 48 pt text frame.
//
// The width MODEL is pure (TorrentColumnWidths.swift); the persistence half
// rides the house PreferencesStore pattern (ephemeral UUID suites only —
// F12, the same setUp/tearDown discipline as AppPreferencesTests). The live
// NSFont measurements below run against the HOST's current font: if a future
// macOS revision changes the metrics, these tests fail loudly and the
// defaults get re-probed — that is the point of measuring instead of
// asserting a frozen number twice.

final class TorrentColumnWidthsTests: XCTestCase {

    // MARK: - Probed constants (measured on this host, 2026-12-27)

    /// "Downloading" at the row's body font — NSFont.systemFont(ofSize:
    /// NSFont.systemFontSize) (macOS body = 13 pt). Probe record: 78.53 pt.
    private static let probedDownloadingTextWidth: CGFloat = 78.53
    /// The widest SF Symbol among the nine pill mappings (internaldrive.fill
    /// at an 11 pt configuration). Probe record: 16 pt.
    private static let probedWidestPillSymbolWidth: CGFloat = 16
    /// Budget for the SwiftUI Label's icon/title spacing (the platform's
    /// default; not directly measurable headlessly — budgeted generously).
    private static let labelSpacingBudget: CGFloat = 8
    /// The "Downloading" pill's total content width: text + widest symbol +
    /// spacing. 102.53 pt — the fact the old 96 pt column violated.
    private static var downloadingPillContentWidth: CGFloat {
        probedDownloadingTextWidth + probedWidestPillSymbolWidth
            + labelSpacingBudget
    }
    /// "100.0%" in monospaced digits at the body font. Probe record:
    /// 48.19 pt — the fact the old 48 pt text frame violated (the wrap).
    private static let probedOneHundredPercentTextWidth: CGFloat = 48.19

    /// The pre-fix literals (the UI bug's baseline — TorrentListColumns'
    /// removed statusWidth/progressTextWidth). Pinned so "the new defaults
    /// are larger" is an assertion against the OLD values, not a vibes check.
    private let oldStatusWidth: CGFloat = 96
    private let oldProgressTextWidth: CGFloat = 48
    private let oldProgressColumnWidth: CGFloat = 132 // 80 + 4 + 48

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.littorrent.tests.column-widths-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        XCTAssertNotNil(defaults, "ephemeral suite \(suiteName ?? "<nil>") could not be created")
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults?.removePersistentDomain(forName: suiteName)
        Thread.sleep(forTimeInterval: 0.15)
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suiteName ?? "<nil>").plist")
        try? FileManager.default.removeItem(at: plist)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - Symptom 1: "Downloading" fits at the DEFAULT status width

    func testDefaultStatusWidthFitsTheDownloadingPill() {
        // Live measurement (host-true): the pill's text alone must fit the
        // default column with room for the symbol — the old 96 pt did not
        // (the user's "Downloadi…" symptom).
        let bodyFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let measured = ("Downloading" as NSString)
            .size(withAttributes: [.font: bodyFont]).width
        XCTAssertEqual(measured, Self.probedDownloadingTextWidth,
                       accuracy: 0.5,
                       "the host's font metrics drifted from the 2026-12-27 probe — re-probe the defaults")
        let pillContent = measured + Self.probedWidestPillSymbolWidth
            + Self.labelSpacingBudget
        XCTAssertGreaterThanOrEqual(
            TorrentColumnWidths.defaultStatusWidth, pillContent,
            "the default status width must fit the 'Downloading' pill in full "
                + "(the user's first symptom); budget \(pillContent) pt")
        // The pinned-budget variant (survives even if the live font probe
        // above is the thing that drifted): the DEFAULTS and the MINIMUM
        // both clear the probed content width — the minimum is the resize
        // contract's floor and must never re-truncate the symptom case.
        XCTAssertGreaterThanOrEqual(
            TorrentColumnWidths.defaultStatusWidth,
            Self.downloadingPillContentWidth,
            "default status width below the probed 'Downloading' pill budget")
        XCTAssertGreaterThanOrEqual(
            TorrentColumnWidths.minStatusWidth,
            Self.downloadingPillContentWidth,
            "the MINIMUM status width must still fit 'Downloading' — resizing "
                + "may shrink the column but never re-break the symptom")
    }

    // MARK: - Symptom 2: "100.0%" never wraps at the default (or minimum) width

    func testProgressTextBudgetFitsOneHundredPercentAtEveryLegalWidth() {
        // Live measurement (host-true), including the fact that PROVES the
        // old width wrapped: 48.19 > 48.
        let monoFont = NSFont.monospacedDigitSystemFont(
            ofSize: NSFont.systemFontSize, weight: .regular)
        let measured = ("100.0%" as NSString)
            .size(withAttributes: [.font: monoFont]).width
        XCTAssertEqual(measured, Self.probedOneHundredPercentTextWidth,
                       accuracy: 0.5,
                       "the host's font metrics drifted from the 2026-12-27 probe — re-probe the defaults")
        XCTAssertGreaterThan(
            measured, oldProgressTextWidth,
            "the probe's whole point: '100.0%' OVERFLOWS the old 48 pt frame "
                + "(the user's '%' drops to a second line)")
        // Default AND minimum text budgets both clear the measurement —
        // the minimum is the resize floor, so even a full shrink never
        // re-wraps the percent.
        XCTAssertGreaterThanOrEqual(
            TorrentColumnWidths().progressTextWidth, measured,
            "the default text budget must fit '100.0%' on one line")
        XCTAssertGreaterThanOrEqual(
            TorrentColumnWidths(
                progressWidth: TorrentColumnWidths.minProgressWidth
            ).progressTextWidth,
            measured,
            "the MINIMUM text budget must still fit '100.0%' — resizing may "
                + "shrink the column but never re-wrap the '%'")
    }

    // MARK: - Defaults are bigger than the pre-fix literals

    func testNewDefaultsAreLargerThanThePreResizeLiterals() {
        // The requirement's "a bit more space by default", as arithmetic.
        XCTAssertGreaterThan(
            TorrentColumnWidths.defaultStatusWidth, oldStatusWidth,
            "the default status width must be larger than the pre-fix 96 pt")
        XCTAssertGreaterThan(
            TorrentColumnWidths.defaultProgressWidth, oldProgressColumnWidth,
            "the default progress column must be larger than the pre-fix 132 pt")
        XCTAssertGreaterThan(
            TorrentColumnWidths().progressTextWidth, oldProgressTextWidth,
            "the default % text budget must be larger than the pre-fix 48 pt")
        // The fresh value IS the defaults (the missing-keys path).
        let fresh = TorrentColumnWidths()
        XCTAssertEqual(fresh.statusWidth, TorrentColumnWidths.defaultStatusWidth)
        XCTAssertEqual(fresh.progressWidth, TorrentColumnWidths.defaultProgressWidth)
    }

    // MARK: - Clamping (the resize contract)

    func testStatusWidthClampsToMinimumAndNameFloorCeiling() {
        // PINNED NUMBERS, not the model's own constants: a clamp test that
        // compares against the same constant the clamp reads cannot catch
        // the constant changing (the mutation would move both sides). The
        // pinned band (2026-12-27 design): min 104, Name floor 80, spacing
        // 8, Progress minimum 134.
        let available: CGFloat = 456 // the 480 pt window minWidth's content width
        // Below the minimum: clamped UP to it (the symptom-case floor).
        XCTAssertEqual(
            TorrentColumnWidths.clampStatusWidth(
                10, alongside: 144, availableContentWidth: available),
            104,
            "status must clamp up to the pinned 104 pt minimum")
        // Way above: clamped to the ceiling that keeps Progress at its
        // MINIMUM and Name at its floor: 456 − 2×8 − 80 − 134 = 226.
        XCTAssertEqual(
            TorrentColumnWidths.clampStatusWidth(
                10_000, alongside: 134, availableContentWidth: available),
            226,
            "status ceiling must be 456−16−80−134 = 226 (Name keeps its 80 pt floor)")
        // In-band: untouched.
        XCTAssertEqual(
            TorrentColumnWidths.clampStatusWidth(
                150, alongside: 144, availableContentWidth: available),
            150)
        // The ceiling tracks the OTHER column's current width: a wide
        // Progress squeezes Status's ceiling (456−16−80−200 = 160; Name
        // keeps its floor either way).
        XCTAssertEqual(
            TorrentColumnWidths.clampStatusWidth(
                10_000, alongside: 200, availableContentWidth: available),
            160)
    }

    func testProgressWidthClampsSymmetrically() {
        // Pinned band, symmetric: min 134; ceiling with Status at its
        // minimum: 456 − 2×8 − 80 − 104 = 256.
        let available: CGFloat = 456
        XCTAssertEqual(
            TorrentColumnWidths.clampProgressWidth(
                10, alongside: 120, availableContentWidth: available),
            134,
            "progress must clamp up to the pinned 134 pt minimum")
        XCTAssertEqual(
            TorrentColumnWidths.clampProgressWidth(
                10_000, alongside: 104, availableContentWidth: available),
            256,
            "progress ceiling must be 456−16−80−104 = 256 (Name keeps its 80 pt floor)")
        XCTAssertEqual(
            TorrentColumnWidths.clampProgressWidth(
                160, alongside: 120, availableContentWidth: available),
            160)
    }

    func testTheMinimumsCoexistAtTheWindowMinimumWidth() {
        // The Name-floor arithmetic's load-bearing fact, PINNED: at the
        // 480 pt window minWidth, BOTH columns at their minimums (104 +
        // 134) still leave Name at or above its floor (80): 456 − 16 −
        // 104 − 134 = 202 ≥ 80.
        XCTAssertEqual(TorrentColumnWidths.minStatusWidth, 104)
        XCTAssertEqual(TorrentColumnWidths.minProgressWidth, 134)
        XCTAssertEqual(TorrentColumnWidths.nameMinimumWidth, 80)
        XCTAssertEqual(TorrentColumnWidths.columnSpacing, 8)
        let leftover: CGFloat = 456 - 16 - 104 - 134
        XCTAssertGreaterThanOrEqual(
            leftover, 80,
            "the minimums must coexist with the Name floor at 480 pt")
    }

    func testSanitizedClampsPersistedGarbage() {
        // Finite out-of-band: clamps to the nearest bound (a user-sized
        // value survives; garbage does not persist wide).
        let clamped = TorrentColumnWidths(
            statusWidth: -5, progressWidth: 100_000).sanitized()
        XCTAssertEqual(clamped.statusWidth, TorrentColumnWidths.minStatusWidth)
        XCTAssertEqual(clamped.progressWidth, TorrentColumnWidths.maxProgressWidth)
        // Non-finite: degrades that field to its DEFAULT (the house
        // per-field degrade rule).
        let nan = TorrentColumnWidths(
            statusWidth: .nan, progressWidth: .infinity).sanitized()
        XCTAssertEqual(nan.statusWidth, TorrentColumnWidths.defaultStatusWidth)
        XCTAssertEqual(nan.progressWidth, TorrentColumnWidths.defaultProgressWidth)
        // In-band: untouched.
        let fine = TorrentColumnWidths(statusWidth: 130, progressWidth: 150)
        XCTAssertEqual(fine.sanitized(), fine)
    }

    // MARK: - Persistence through the house PreferencesStore pattern

    func testColumnWidthsRoundTripThroughTheStore() {
        let store = PreferencesStore(defaults: defaults)
        let custom = TorrentColumnWidths(statusWidth: 150, progressWidth: 175)
        var preferences = AppPreferences()
        preferences.columnWidths = custom
        store.save(preferences)

        let loaded = store.load()
        XCTAssertEqual(loaded.columnWidths, custom,
                       "columnWidths did not round-trip through the store")
        // ... and the OTHER fields still round-trip alongside (per-key
        // independence: the new keys did not break the old ones).
        XCTAssertEqual(loaded.nameFilter, "")
        XCTAssertEqual(loaded.statusFilter, .all)
        XCTAssertEqual(loaded.rowSort, .none)
        // The write side emits one key per width (the persisted format).
        XCTAssertNotNil(defaults.object(forKey: "columnStatusWidth"))
        XCTAssertNotNil(defaults.object(forKey: "columnProgressWidth"))
    }

    func testCorruptWidthKeyDegradesOnlyThatWidth() {
        // The per-key promise, extended to the new fields: a corrupt width
        // key degrades exactly THAT width; the other width and every other
        // field survive.
        let store = PreferencesStore(defaults: defaults)
        store.save(AppPreferences(
            nameFilter: "keep-me",
            columnWidths: TorrentColumnWidths(statusWidth: 130,
                                              progressWidth: 160)))
        defaults.set("not-a-number", forKey: "columnStatusWidth")

        let loaded = store.load()
        XCTAssertEqual(loaded.columnWidths.statusWidth,
                       TorrentColumnWidths.defaultStatusWidth,
                       "a corrupt width key must degrade to that width's default")
        XCTAssertEqual(loaded.columnWidths.progressWidth, 160,
                       "a corrupt key must not affect the other width")
        XCTAssertEqual(loaded.nameFilter, "keep-me",
                       "a corrupt key must not affect the other fields")
    }

    func testWidthsSurviveOtherFieldWrites() {
        // The merge-on-write contract's width half (the list view is the
        // THIRD disjoint holder): a toolbar-style write (load → apply ONE
        // field → save) must PRESERVE the widths, exactly as it must
        // preserve a window-owned saveLocation. A writer that saved a
        // whole fresh struct clobbering the widths FAILS here.
        let store = PreferencesStore(defaults: defaults)
        let widths = TorrentColumnWidths(statusWidth: 145, progressWidth: 180)
        var seeded = AppPreferences()
        seeded.columnWidths = widths
        store.save(seeded)

        var merged = store.load()          // the toolbar's writeThrough shape
        merged.nameFilter = "toolbar just typed"
        store.save(merged)

        XCTAssertEqual(store.load().columnWidths, widths,
                       "a filter write clobbered the persisted column widths "
                           + "(merge-on-write violated)")
    }

    func testLoadSanitizesPersistedWidthsIntoTheBand() {
        // A persisted value outside the absolute band (e.g. written by an
        // older build with different bounds, or hand-edited) comes back
        // clamped, never raw.
        let store = PreferencesStore(defaults: defaults)
        defaults.set(10.0, forKey: "columnStatusWidth")
        defaults.set(10_000.0, forKey: "columnProgressWidth")

        let loaded = store.load()
        XCTAssertEqual(loaded.columnWidths.statusWidth,
                       TorrentColumnWidths.minStatusWidth)
        XCTAssertEqual(loaded.columnWidths.progressWidth,
                       TorrentColumnWidths.maxProgressWidth)
    }
}