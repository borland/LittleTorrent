// LittleTorrent — app layer: the torrent list's resizable column widths.
//
// Single source of truth for the Status and Progress column widths: the
// header and row views consume ONE value threaded from the list view's
// single @State — no width literal lives in either view, so labels cannot
// drift from columns.
//
// Widths persist via AppPreferences.columnWidths (one UserDefaults key
// per width — a missing/corrupt key degrades exactly that field).
// Clamping is pure here (testable):
//  - each column has an absolute MINIMUM that still fits the "Downloading"
//    pill and "100.0%" on one line — resizing can never re-break the
//    rendering;
//  - each column has an absolute MAXIMUM (a garbage guard for persisted
//    values) and a dynamic ceiling from the window's content width minus
//    the other column's current width and the Name floor — Name absorbs
//    the remainder and never collapses below `nameMinimumWidth`.
//
// There is no reset-to-defaults path: widths persist until dragged again.

import CoreGraphics

// MARK: - The width model

/// The resizable torrent list's Status and Progress column widths. The
/// Name column is not stored: it is the flexible remainder
/// (`maxWidth: .infinity`), so only the two fixed columns need state.
struct TorrentColumnWidths: Codable, Equatable {
    var statusWidth: CGFloat
    /// The Progress column's TOTAL width — fixed bar + inner spacing +
    /// percent text; resizing Progress changes the TEXT budget.
    var progressWidth: CGFloat

    init(statusWidth: CGFloat = TorrentColumnWidths.defaultStatusWidth,
         progressWidth: CGFloat = TorrentColumnWidths.defaultProgressWidth) {
        self.statusWidth = statusWidth
        self.progressWidth = progressWidth
    }

    // MARK: Defaults

    /// Fits the "Downloading" pill and every short state label; the two
    /// long labels truncate by design and resizing is for them.
    static let defaultStatusWidth: CGFloat = 120
    /// 60 pt text budget — "100.0%" measures 48.19 pt and a text frame
    /// below the measurement makes SwiftUI WRAP instead of truncate.
    static let defaultProgressWidth: CGFloat = 144

    // MARK: Clamps (the resize contract)

    /// ~102.5 pt fits the "Downloading" pill; 104 keeps a margin so the
    /// minimum resize never re-truncates it.
    static let minStatusWidth: CGFloat = 104
    /// The % text floor (50 pt) is above the 48.19 pt measurement, so the
    /// minimum resize never re-wraps it.
    static let minProgressWidth: CGFloat = 134
    /// Garbage guard for persisted values only; the live drag ceiling is
    /// the dynamic clamp below, tighter at every real window size.
    static let maxStatusWidth: CGFloat = 320
    static let maxProgressWidth: CGFloat = 400
    /// The dynamic ceilings keep Name at or above this width however far
    /// the fixed columns are dragged wider (Name gets exactly 80 pt at
    /// the 480 pt window minWidth).
    static let nameMinimumWidth: CGFloat = 80

    // MARK: Progress column innards (fixed; not resizable)

    /// Resizing gives the extra space to the percent text.
    static let progressBarWidth: CGFloat = 80
    static let progressInnerSpacing: CGFloat = 4
    /// Shared by header and rows; the dynamic clamps need it to keep the
    /// Name floor exact.
    static let columnSpacing: CGFloat = 8

    /// Derived — never stored separately, so bar/text/column can never
    /// disagree.
    var progressTextWidth: CGFloat {
        progressWidth - TorrentColumnWidths.progressBarWidth
            - TorrentColumnWidths.progressInnerSpacing
    }

    // MARK: Clamping (pure — the resize contract, XCTest-able)

    /// The largest Status width that leaves the Progress column at its
    /// current (`alongside`) width and Name at its floor, within
    /// `availableContentWidth` (the header band's inner width). The floor
    /// wins when the window is too narrow for even the minimums.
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

    /// Per-field degrade: NaN/infinite garbage falls back to the field's
    /// DEFAULT; an out-of-band finite value clamps to the nearest bound
    /// (a user-sized value survives a bounds change). Applied by
    /// `PreferencesStore.load()`.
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