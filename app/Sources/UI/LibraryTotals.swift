// LittleTorrent — app layer: library-wide footer aggregates + empty-list
// classification (Minor Aesthetics, improvements.md 2026-12-27: the status
// bar/footer requirement and the "Blank Canvas" fix).
//
// Boundary discipline (2a-Q1(a)): app/Sources/UI/ — pure Foundation only;
// no bridge, no engine, no views. The display strings reuse the house
// `RowPresentation` formatters (the footer's speeds are NOT a second speed
// formatter).
//
// 🔴 THE GLOBAL-STATE SEAM (the user's explicit tweak, recorded verbatim):
// "this status bar should always show the global state, irrespective of any
// filters applied to the table."
// `LibraryAggregates.totals(for:)` takes the FULL row list, and the view
// model's `globalTotals` (TorrentListViewModel.swift) feeds it from `rows`
// — NEVER from `visibleRows`. The filter/sort pipeline derives
// `visibleRows` only; `rows` is the untouched library (resolution 7's same
// invariant, for a different consumer). `LibraryTotalsTests` pins the
// filter-independence at the view-model seam: rewiring `globalTotals` to
// `visibleRows` fails `testGlobalTotalsIgnoreNameAndStatusFilters` by
// name.
//
// TWO production consumers ride the seam (2026-12-27): the status-bar
// footer (this file's readouts) and the DOCK-badge overlay (DockBadge.swift
// — `DockBadgeController.refresh()` reads `globalTotals`; the dock speeds
// are global for the same reason the footer's are: a filter hiding every
// torrent must not hide the transfers). No parallel totals computation
// exists for either consumer.

import Foundation

// MARK: - Aggregates

/// The footer's readouts: whole-library totals, computed over EVERY row
/// regardless of the display filters (see the file header's global-state
/// seam note).
struct LibraryTotals: Equatable {
    /// Sum of `downloadRate` (bytes/second) over all rows. The engine
    /// reports 0 for torrents with no traffic (paused included), so the
    /// sum is the honest global rate — no per-state filtering here.
    var totalDownloadRate: Int
    /// Sum of `uploadRate` (bytes/second) over all rows.
    var totalUploadRate: Int
    /// Number of rows whose state is ACTIVE — the established predicate
    /// `TorrentState.isActive` (Engine/TorrentStatus.swift): checking,
    /// checkingResumeData, fetchingMetadata, downloading, seeding,
    /// allocating, moving count; paused, queued, and stopped (added by
    /// the 2026-12-27 pause/stop fix — a stopped torrent has no engine
    /// presence and does no work) do NOT; a nil state (no refresh has
    /// observed one yet — 3b) does NOT (no fact, no count — the same
    /// "unknown is not a guess" discipline as the status filter's F4
    /// rule). This is the SAME notion the toolbar's "Active" status
    /// filter rides on (`TorrentStatusFilter.active`), so the footer's
    /// number and the filter's meaning cannot drift.
    var activeCount: Int

    /// The footer's download-speed readout ("↓ 1.5 MB/s") — the house
    /// `RowPresentation.speedText` formatter (binary units, honest zeros,
    /// clamped negatives) behind the down-arrow glyph. The glyph lives in
    /// the presentation string, not the formatter — same split as
    /// `TorrentRow.downSpeedText`.
    var downSpeedText: String {
        "↓ " + RowPresentation.speedText(totalDownloadRate)
    }

    /// The footer's upload-speed readout ("↑ 340.0 KB/s").
    var upSpeedText: String {
        "↑ " + RowPresentation.speedText(totalUploadRate)
    }

    /// The footer's active-count readout, pluralized honestly:
    /// "0 active torrents", "1 active torrent", "3 active torrents".
    var activeText: String {
        activeCount == 1 ? "1 active torrent" : "\(activeCount) active torrents"
    }
}

/// Pure whole-library aggregation — the footer's math, unit-testable
/// without a window or an engine.
enum LibraryAggregates {
    /// Totals over `rows` — the FULL library. Pass `visibleRows` and the
    /// footer would lie about the global state (the user's tweak exists
    /// precisely to forbid that); the view model's `globalTotals` seam is
    /// the only production caller and reads `rows`.
    ///
    /// Sums are plain `+` over the raw facts: engine rates are never
    /// negative in practice (the frozen TorrentStatus docs), and
    /// `RowPresentation.speedText` clamps at display anyway — the
    /// aggregation does not fabricate corrections the engine did not
    /// report (the same honesty rule as `peerText`'s inconsistent-input
    /// case).
    static func totals(for rows: [TorrentRow]) -> LibraryTotals {
        LibraryTotals(
            totalDownloadRate: rows.reduce(0) { $0 + $1.downloadRate },
            totalUploadRate: rows.reduce(0) { $0 + $1.uploadRate },
            activeCount: rows.count { $0.state?.isActive ?? false })
    }
}

// MARK: - Empty-list classification

/// Which "Blank Canvas" fix (Minor Aesthetics) the empty list area shows —
/// the two honest cases kept DISTINCT (conflating them would tell a user
/// with torrents that they have none):
///  - `.libraryEmpty`   — the library itself is EMPTY (nothing added yet):
///                        the onboarding case; the view offers the add
///                        action.
///  - `.noFilterMatch`  — the library has torrents but the FILTERS hide
///                        every one of them: the search-misses case; the
///                        view offers to clear the filters. (Standard
///                        macOS pattern — Mail/Finder distinguish "no
///                        items" from "no matches".)
/// The classification is pure count logic so it is unit-testable; the
/// view model's `emptyListState` seam feeds it the real derived counts.
enum EmptyListState: Equatable {
    case libraryEmpty
    case noFilterMatch

    /// Classify from the two counts: `rowsCount` = the FULL library,
    /// `visibleCount` = the filtered display list. Returns nil when the
    /// visible list has content (no empty-state chrome needed).
    /// `visibleCount > rowsCount` cannot occur (filtering only removes) —
    /// a library-empty result requires visibleCount == 0 AND
    /// rowsCount == 0.
    static func classify(rowsCount: Int, visibleCount: Int) -> EmptyListState? {
        guard visibleCount == 0 else { return nil }
        return rowsCount == 0 ? .libraryEmpty : .noFilterMatch
    }
}