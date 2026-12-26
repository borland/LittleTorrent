// LittleTorrent — app layer: the torrent list's resizable column widths
// (UI bug fix, improvements.md 2026-12-27: "The list column headers aren't
// resizeable and they aren't sized correctly").
//
// Boundary discipline (2a-Q1(a)): app/Sources/UI/ — pure value type over
// CoreFoundation/CoreGraphics numbers only; no bridge, no engine, no views.
// Unit-tested in `TorrentColumnWidthsTests.swift`.
//
// THE SINGLE SOURCE OF TRUTH for the Status and Progress column widths.
// `TorrentListHeaderView` (the labels AND their drag-to-resize dividers) and
// `TorrentRowView` (the cells) consume ONE `TorrentColumnWidths` value,
// threaded from the list view's single @State — no width literal lives in
// either view, so the header labels cannot drift from the row columns
// (the pre-fix `TorrentListColumns` static-literal discipline this replaces;
// see the type doc there for what remained).
//
// The user-reported symptoms this fixes at DEFAULT widths (measured on this
// host 2026-12-27 with AppKit font metrics — the probe is the positive
// control, the same discipline StatusPill.swift applies to symbol names):
//  - "Downloading" rendered "Downloadi…" — the pill needs the text (78.53 pt
//    at the 13 pt system font) + the SF Symbol (13 pt for
//    arrow.down.circle.fill; the WIDEST pill symbol, internaldrive.fill, is
//    16 pt) + the Label's icon/title spacing (8 pt budgeted): ~102.5 pt,
//    over the old 96 pt column. New default: 120 pt.
//  - "100%" wrapped its "%" to a second line — "100.0%" in monospaced digits
//    at 13 pt measures 48.19 pt, OVER the old 48 pt text frame, so SwiftUI
//    wrapped instead of truncating. New default text budget: 60 pt (column
//    144 = 80 bar + 4 inner spacing + 60 text), plus a `.lineLimit(1)` on
//    the percent text so a pathological font can WRAP-never, truncate at worst.
//
// Widths are USER-RESIZABLE via the header's drag dividers and PERSISTED
// through the house PreferencesStore pattern (AppPreferences.columnWidths,
// one UserDefaults key per width — a missing/corrupt key degrades exactly
// that field). Clamping is a PURE function here (XCTest-able):
//  - each column has an absolute MINIMUM that still fits the two symptom
//    cases ("Downloading" pill / "100.0%" one line) — resizing can shrink a
//    column but never re-break the reported rendering;
//  - each column has an absolute MAXIMUM (a garbage guard for persisted
//    values) AND a dynamic ceiling derived from the window's content width
//    minus the OTHER column's CURRENT width and the Name column's floor — the
//    Name column absorbs the remainder and never collapses below
//    `nameMinimumWidth`, even at the window's 480 pt minWidth.
//
// There is NO reset-to-defaults path: widths persist until the user drags
// them again (documented decision — the house preference pattern has no
// per-field reset either).

import CoreGraphics

// MARK: - The width model

/// The resizable torrent list's Status and Progress column widths.
///
/// The Name column is NOT stored: it is the flexible remainder (the header
/// and rows both give it `maxWidth: .infinity`), so only the two fixed
/// columns need state. `progressWidth` is the Progress column's TOTAL width;
/// the bar inside it is fixed (`progressBarWidth`) and the percent text takes
/// the remainder (`progressTextWidth`) — resizing Progress therefore widens/
/// narrows the TEXT budget, which is exactly the cell the "100%" wrap
/// symptom lived in.
struct TorrentColumnWidths: Codable, Equatable {
    /// Status column width (pt) — the pill/label cell in both header and row.
    var statusWidth: CGFloat
    /// Progress column TOTAL width (pt) — bar + inner spacing + % text.
    var progressWidth: CGFloat

    init(statusWidth: CGFloat = TorrentColumnWidths.defaultStatusWidth,
         progressWidth: CGFloat = TorrentColumnWidths.defaultProgressWidth) {
        self.statusWidth = statusWidth
        self.progressWidth = progressWidth
    }

    // MARK: Defaults (the "a bit more space by default" half of the fix)

    /// Default Status width. Old value: 96 (truncated "Downloading" + pill —
    /// the user's first symptom). New: 120 — fits the symptom case with
    /// ~17 pt margin AND every short state label ("Seeding", "Paused",
    /// "Queued", "Checking", "Allocating", "Moving"); the two long labels
    /// ("Fetching metadata", "Checking resume data") still truncate by
    /// design at default and are what resizing is FOR.
    static let defaultStatusWidth: CGFloat = 120
    /// Default Progress column total. Old value: 132 (80 bar + 4 + 48 text —
    /// the 48 pt text frame measured 48.19 pt for "100.0%" and WRAPPED — the
    /// user's second symptom). New: 144 (60 pt text budget, ~12 pt margin).
    static let defaultProgressWidth: CGFloat = 144

    // MARK: Clamps (the resize contract)

    /// Minimum Status width. Fits the symptom case at the floor: the
    /// "Downloading" pill needs ~102.5 pt (78.53 text + 16 widest pill
    /// symbol + 8 spacing budget); 104 keeps a margin above that so even the
    /// minimum resize never re-truncates "Downloading".
    static let minStatusWidth: CGFloat = 104
    /// Minimum Progress column total. The % text floor is 50 pt
    /// (`minProgressWidth` − 80 bar − 4 spacing) — above the measured
    /// 48.19 pt of "100.0%", so the minimum resize never re-wraps it.
    static let minProgressWidth: CGFloat = 134
    /// Absolute MAXIMUM Status width — a garbage guard for PERSISTED values
    /// only; the live drag ceiling is the dynamic `clampStatusWidth` below
    /// (window-width-derived, and tighter than this at every real window size).
    static let maxStatusWidth: CGFloat = 320
    /// Absolute MAXIMUM Progress column total (see `maxStatusWidth`).
    static let maxProgressWidth: CGFloat = 400
    /// The Name column's floor: the dynamic ceilings keep Name at or above
    /// this width no matter how far the fixed columns are dragged wider
    /// (arithmetic at the 480 pt window minWidth: content 456 = 2×12
    /// padding; minus 2×8 HStack spacing = 440 for columns; the defaults
    /// 120 + 144 leave Name 176 pt; the ceilings leave it exactly 80).
    static let nameMinimumWidth: CGFloat = 80

    // MARK: Progress column innards (fixed; not resizable)

    /// The progress BAR's fixed width inside the Progress column (unchanged
    /// from the pre-resize design — resizing gives the extra space to the
    /// percent text, the cell that had the wrap symptom).
    static let progressBarWidth: CGFloat = 80
    /// Spacing between the bar and the % text inside the Progress column.
    static let progressInnerSpacing: CGFloat = 4
    /// HStack spacing between the three columns — shared by header and rows
    /// (the pre-resize `TorrentListColumns.spacing` literal now lives HERE,
    /// because the dynamic clamps below need it to keep the Name floor exact;
    /// `TorrentListColumns.spacing` forwards to this so there is still ONE
    /// value).
    static let columnSpacing: CGFloat = 8

    /// The % text's width budget: the column total minus the fixed bar and
    /// the inner spacing. Derived — never stored separately, so bar/text/
    /// column can never disagree.
    var progressTextWidth: CGFloat {
        progressWidth - TorrentColumnWidths.progressBarWidth
            - TorrentColumnWidths.progressInnerSpacing
    }

    // MARK: Clamping (pure — the resize contract, XCTest-able)

    /// The largest Status width that still leaves the Progress column at its
    /// CURRENT (`alongside`) width and Name at its floor, within
    /// `availableContentWidth` (the
    /// header band's inner width — content width net of BOTH horizontal
    /// paddings). The floor wins when the window is too narrow for even the
    /// minimums (never reachable at the 480 pt window minWidth: 104 + 134 +
    /// 16 + 80 = 334 ≤ 456).
    static func clampStatusWidth(
        _ candidate: CGFloat,
        alongside progressWidth: CGFloat,
        availableContentWidth: CGFloat
    ) -> CGFloat {
        let ceiling = availableContentWidth
            - 2 * columnSpacing
            - nameMinimumWidth
            - progressWidth
        return min(max(candidate, minStatusWidth), max(minStatusWidth, ceiling))
    }

    /// The symmetric Progress-column clamp (see `clampStatusWidth`).
    static func clampProgressWidth(
        _ candidate: CGFloat,
        alongside statusWidth: CGFloat,
        availableContentWidth: CGFloat
    ) -> CGFloat {
        let ceiling = availableContentWidth
            - 2 * columnSpacing
            - nameMinimumWidth
            - statusWidth
        return min(max(candidate, minProgressWidth), max(minProgressWidth, ceiling))
    }

    /// Clamps a PERSISTED value into the absolute [min, max] band, with the
    /// non-finite guard: NaN/infinite garbage degrades that field to its
    /// DEFAULT (the house per-field degrade rule), an out-of-band finite
    /// value clamps to the nearest bound (a user-sized value survives a
    /// bounds change instead of being discarded). Applied by
    /// `PreferencesStore.load()` so every consumer sees in-band widths.
    func sanitized() -> TorrentColumnWidths {
        func clean(_ value: CGFloat, fallback: CGFloat,
                   min: CGFloat, max: CGFloat) -> CGFloat {
            guard value.isFinite else { return fallback }
            return Swift.min(Swift.max(value, min), max)
        }
        return TorrentColumnWidths(
            statusWidth: clean(statusWidth,
                               fallback: TorrentColumnWidths.defaultStatusWidth,
                               min: TorrentColumnWidths.minStatusWidth,
                               max: TorrentColumnWidths.maxStatusWidth),
            progressWidth: clean(progressWidth,
                                 fallback: TorrentColumnWidths.defaultProgressWidth,
                                 min: TorrentColumnWidths.minProgressWidth,
                                 max: TorrentColumnWidths.maxProgressWidth))
    }
}