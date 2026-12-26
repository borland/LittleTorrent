// LittleTorrent — app layer: row filter/sort pure functions (piece 5b).
//
// Boundary discipline (2a-Q1(a)): this lives in app/Sources/UI/ and must
// never name a bridge type — only EngineLibtorrent/ touches the bridge. It
// depends only on the frozen value types in Engine/ and 5a's preference
// value types (AppPreferences.swift — same directory, same layer).
//
// These are PURE matching/sort functions (breakdown-5.md §5b): no engine,
// no state, no views — the XCTest surface. The view model's `visibleRows`
// consumes them; `rows` itself is NEVER mutated by filtering/sorting
// (resolution 7 — AE list/count read `rows` unfiltered, so step 4's proven
// semantics hold regardless of the display filters).

import Foundation

// MARK: - Filtering

/// Pure row-matching predicates for the display filter.
enum RowFilter {
    /// Whether `row` passes the NAME filter: a case-insensitive substring of
    /// the DISPLAY name (F3's "Fetching metadata…" fallback included), with
    /// an EMPTY query matching all rows (the documented default).
    static func matchesName(_ row: TorrentRow, query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return row.displayName.localizedCaseInsensitiveContains(query)
    }

    /// Whether `row` passes the STATUS filter: 5a's single bucket mapping,
    /// consumed — never duplicated (the 5a hand-off rule). A NIL state
    /// (no refresh has observed one yet — F3/F4) matches ONLY `.all`:
    /// treating nil as paused/queued/active would encode a guess that
    /// burned 2f/2i/3c. A just-added row vanishing from every non-All
    /// filter until the first refresh is correct, documented behavior.
    static func matchesStatus(_ row: TorrentRow, filter: TorrentStatusFilter) -> Bool {
        filter.matches(row.state)
    }
}

// MARK: - Sorting

/// Pure row ordering for the display list. Every sort is STABLE (Swift's
/// `sorted(by:)` guarantees stability): rows with equal keys keep add
/// order, so `.none` (add order) and tie-breaking are deterministic.
enum RowSorting {
    /// Returns `rows` ordered by `sort`:
    ///  - `.none`     — add order, unchanged (the default; preserves today's
    ///                  behavior and the AE `list` order; the picker labels it
    ///                  "Added Order" — RowSort.menuLabel).
    ///  - `.name`     — case-insensitive ascending by display name
    ///                  (lowercased comparison — deterministic on every
    ///                  host, unlike a locale-dependent ordering).
    ///  - `.progress` — DESCENDING by progress (most-progressed first).
    ///  - `.state`    — ascending by display label (`RowPresentation.
    ///                  stateLabel`, plain `<` on the pinned label strings
    ///                  — deterministic); rows with a NIL state (no fact
    ///                  observed yet) sort FIRST — they carry the least
    ///                  information. (The label ordering for nil is the
    ///                  executor's-latitude detail; documented here and
    ///                  pinned by XCTest.)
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