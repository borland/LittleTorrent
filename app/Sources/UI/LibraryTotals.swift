// LittleTorrent — app layer: library-wide footer aggregates + empty-list
// classification. Pure Foundation; display strings reuse the
// `RowPresentation` formatters (no second speed formatter).
//
// GLOBAL-STATE SEAM: the status bar must always show the GLOBAL state,
// irrespective of any table filters. `LibraryAggregates.totals(for:)`
// takes the FULL row list; the view model's `globalTotals` feeds it from
// `rows`, never `visibleRows`. The footer and the dock-badge overlay
// (DockBadge.swift) both ride this seam — no parallel totals computation.

import Foundation

// MARK: - Aggregates

/// Whole-library totals, computed over every row regardless of display
/// filters.
struct LibraryTotals: Equatable {
    /// The engine reports 0 for torrents with no traffic (paused
    /// included), so the plain sum is the honest global rate.
    var totalDownloadRate: Int
    var totalUploadRate: Int
    /// Rows matching `TorrentState.isActive` — the same predicate the
    /// toolbar's "Active" filter rides on, so footer and filter cannot
    /// drift. A nil state (unobserved) does not count.
    var activeCount: Int

    var downSpeedText: String {
        "↓ " + RowPresentation.speedText(totalDownloadRate)
    }

    var upSpeedText: String {
        "↑ " + RowPresentation.speedText(totalUploadRate)
    }

    var activeText: String {
        activeCount == 1 ? "1 active torrent" : "\(activeCount) active torrents"
    }
}

/// Pure whole-library aggregation — unit-testable without a window or
/// engine.
enum LibraryAggregates {
    /// Pass `rows`, never `visibleRows` — otherwise the footer would lie
    /// about the global state. Sums are plain `+`: the aggregation does
    /// not fabricate corrections the engine did not report.
    static func totals(for rows: [TorrentRow]) -> LibraryTotals {
        LibraryTotals(
            totalDownloadRate: rows.reduce(0) { $0 + $1.downloadRate },
            totalUploadRate: rows.reduce(0) { $0 + $1.uploadRate },
            activeCount: rows.count { $0.state?.isActive ?? false })
    }
}

// MARK: - Empty-list classification

/// The two empty cases kept distinct: conflating them would tell a user
/// with torrents that they have none. `.libraryEmpty` = nothing added
/// (onboarding); `.noFilterMatch` = torrents exist but filters hide them
/// (offer to clear filters) — the standard macOS Mail/Finder pattern.
enum EmptyListState: Equatable {
    case libraryEmpty
    case noFilterMatch

    /// Returns nil when the visible list has content.
    static func classify(rowsCount: Int, visibleCount: Int) -> EmptyListState? {
        guard visibleCount == 0 else { return nil }
        return rowsCount == 0 ? .libraryEmpty : .noFilterMatch
    }
}