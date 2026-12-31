// LittleTorrent — app layer: row filter/sort pure functions.
// UI code here must never name a bridge type.
//
// `visibleRows` consumes these; `rows` itself is never mutated by
// filtering/sorting — AE list/count read `rows` unfiltered, so display
// filters can't change what those report.

import Foundation

// MARK: - Filtering

enum RowFilter {
    /// Case-insensitive substring of the DISPLAY name (the
    /// "Fetching metadata…" fallback included); an empty query matches all.
    static func matchesName(_ row: TorrentRow, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return row.displayName.localizedCaseInsensitiveContains(query)
    }

    /// A nil state (unobserved) matches only `.all` — treating it as
    /// paused/queued/active would encode a guess. A just-added row
    /// vanishing from non-All filters until the first refresh is
    /// correct, documented behavior.
    static func matchesStatus(_ row: TorrentRow, filter: TorrentStatusFilter) -> Bool {
        filter.matches(row.state)
    }
}

// MARK: - Sorting

/// Every sort is stable: equal keys keep add order, so tie-breaking is
/// deterministic.
enum RowSorting {
    /// `.name` compares lowercased (deterministic on every host, unlike
    /// locale-dependent ordering). `.state` sorts nil-state rows FIRST —
    /// they carry the least information.
    static func sorted(_ rows: [TorrentRow], by sort: RowSort) -> [TorrentRow] {
        switch sort {
        case .none:
            return rows
        case .name:
            return rows.sorted { $0.displayName.lowercased() < $1.displayName.lowercased() }
        case .progress:
            return rows.sorted { $0.progress > $1.progress }
        case .state:
            return rows.sorted { lhs, rhs in
                switch (lhs.state, rhs.state) {
                case (nil, nil): return false
                case (nil, _): return true    // no fact yet -> first
                case (_, nil): return false
                case let (left?, right?):
                    return RowPresentation.stateLabel(left)
                        < RowPresentation.stateLabel(right)
                }
            }
        }
    }
}