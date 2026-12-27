import XCTest
@testable import LittleTorrent

// The footer's aggregates and the empty-list classification
// (LibraryTotals.swift), pinned non-vacuously — sum math at non-trivial
// values, the ACTIVE predicate per state, display-string wiring, and the
// empty-vs-filtered distinction.
//
// 🔴 The view-model seams are mutation pins: the footer shows the GLOBAL
// state irrespective of the table's filters.
// testGlobalTotalsIgnoreNameAndStatusFilters fails BY NAME if
// `TorrentListViewModel.globalTotals` is ever rewired from `rows` to
// `visibleRows`, and testEmptyListStateSeamUsesRealDerivedCounts fails if
// the empty-state seam stops classifying over the REAL derived counts.
// The seams drive FakeEngine (no libtorrent, no bridge, no window).

final class LibraryTotalsTests: XCTestCase {

    private let savePath = URL(fileURLWithPath: "/tmp/lt-xctest-totals")

    // MARK: Pure aggregation math

    func testTotalsSumRatesAndCountActive() {
        let rows = [
            TorrentRow(id: "a", name: "a", progress: 0.5, state: .downloading,
                       downloadRate: 1536, uploadRate: 1024),
            TorrentRow(id: "b", name: "b", progress: 1.0, state: .seeding,
                       downloadRate: 0, uploadRate: 1024 * 1024),
            TorrentRow(id: "c", name: "c", progress: 0.0, state: .paused,
                       downloadRate: 7, uploadRate: 3),
            // nil state: rates still SUM (an unobserved row honestly
            // contributes what it has), but the row is NOT counted active.
            TorrentRow(id: "d", name: "d", progress: 0.0, state: nil,
                       downloadRate: 1, uploadRate: 0),
        ]
        let totals = LibraryAggregates.totals(for: rows)
        XCTAssertEqual(totals.totalDownloadRate, 1536 + 0 + 7 + 1)
        XCTAssertEqual(totals.totalUploadRate, 1024 + 1024 * 1024 + 3 + 0)
        XCTAssertEqual(totals.activeCount, 2)
    }

    func testActivePredicateCoversEveryState() {
        // The state table is guarded against silent shrinkage (count
        // guard — same discipline as the other state tables).
        let activeStates: [TorrentState] = [
            .checking, .checkingResumeData, .fetchingMetadata,
            .downloading, .seeding, .allocating, .moving,
        ]
        XCTAssertEqual(activeStates.count, 7)
        let rows = activeStates.enumerated().map { index, state in
            TorrentRow(id: "active-\(index)", name: "", progress: 0.0,
                       state: state)
        }
        XCTAssertEqual(LibraryAggregates.totals(for: rows).activeCount, 7)

        let heldTotals = LibraryAggregates.totals(for: [
            TorrentRow(id: "p", name: "", progress: 0.0, state: .paused),
            TorrentRow(id: "q", name: "", progress: 0.0, state: .queued),
            TorrentRow(id: "s", name: "", progress: 0.0, state: .stopped),
        ])
        XCTAssertEqual(heldTotals.activeCount, 0,
                       "paused, queued and stopped (2026-12-27 pause/stop "
                       + "fix) must not count as active")
        let nilTotals = LibraryAggregates.totals(for: [
            TorrentRow(id: "n", name: "", progress: 0.0, state: nil),
        ])
        XCTAssertEqual(nilTotals.activeCount, 0,
                       "a nil-state row must not count as active")
    }

    func testEmptyLibraryTotalsAreHonestZeros() {
        let totals = LibraryAggregates.totals(for: [])
        XCTAssertEqual(totals,
                       LibraryTotals(totalDownloadRate: 0,
                                     totalUploadRate: 0, activeCount: 0))
        XCTAssertEqual(totals.downSpeedText, "↓ 0 B/s")
        XCTAssertEqual(totals.upSpeedText, "↑ 0 B/s")
        XCTAssertEqual(totals.activeText, "0 active torrents")
    }

    // MARK: Display strings (glyph + house formatter wiring)

    func testTotalsDisplayStringsWireRightFieldToRightFormatter() {
        // Swapping downloadRate/uploadRate, dropping the glyph, or
        // bypassing RowPresentation.speedText fails here.
        let totals = LibraryTotals(
            totalDownloadRate: 1536, totalUploadRate: 1024 * 1024,
            activeCount: 1)
        XCTAssertEqual(totals.downSpeedText, "↓ 1.5 KB/s")
        XCTAssertEqual(totals.upSpeedText, "↑ 1.0 MB/s")
    }

    func testActiveTextPluralization() {
        XCTAssertEqual(
            LibraryTotals(totalDownloadRate: 0, totalUploadRate: 0,
                          activeCount: 0).activeText,
            "0 active torrents")
        XCTAssertEqual(
            LibraryTotals(totalDownloadRate: 0, totalUploadRate: 0,
                          activeCount: 1).activeText,
            "1 active torrent")
        XCTAssertEqual(
            LibraryTotals(totalDownloadRate: 0, totalUploadRate: 0,
                          activeCount: 3).activeText,
            "3 active torrents")
    }

    // MARK: Empty-list classification (pure)

    func testEmptyListStateClassification() {
        XCTAssertEqual(EmptyListState.classify(rowsCount: 0, visibleCount: 0),
                       .libraryEmpty,
                       "empty library must classify as libraryEmpty")
        XCTAssertEqual(EmptyListState.classify(rowsCount: 3, visibleCount: 0),
                       .noFilterMatch,
                       "filtered-to-nothing must classify as noFilterMatch — "
                       + "NOT libraryEmpty (conflating them would tell a "
                       + "user with torrents that they have none)")
        XCTAssertEqual(EmptyListState.classify(rowsCount: 1, visibleCount: 0),
                       .noFilterMatch)
        XCTAssertNil(EmptyListState.classify(rowsCount: 3, visibleCount: 2),
                     "a non-empty visible list needs no empty-state chrome")
        XCTAssertNil(EmptyListState.classify(rowsCount: 1, visibleCount: 1))
    }

    // MARK: View-model seams (the mutation pins)

    @MainActor
    func testGlobalTotalsIgnoreNameAndStatusFilters() async throws {
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        let alpha = try await vm.addMagnet(link: "magnet:?xt=urn:btih:a&dn=alpha")
        let beta = try await vm.addMagnet(link: "magnet:?xt=urn:btih:b&dn=beta")
        engine.fakeTorrent(alpha)?.setStatus(
            makeFakeStatus(name: "alpha", progress: 0.5, state: .downloading,
                           downloadRate: 1536, uploadRate: 100))
        engine.fakeTorrent(beta)?.setStatus(
            makeFakeStatus(name: "beta", progress: 1.0, state: .seeding,
                           downloadRate: 0, uploadRate: 2048))
        await vm.refreshStatuses()
        XCTAssertEqual(vm.rows.count, 2)

        // Sanity: the filters REALLY narrow the visible list to one row —
        // without this the test would pass vacuously against an
        // unfiltered list.
        vm.setNameFilter("alpha")
        vm.setStatusFilter(.downloading)
        XCTAssertEqual(vm.visibleRows.map { $0.name }, ["alpha"])

        let totals = vm.globalTotals
        XCTAssertEqual(totals.totalDownloadRate, 1536)
        XCTAssertEqual(totals.totalUploadRate, 2148,
                       "beta's upload rate must count despite beta being "
                       + "filtered out")
        XCTAssertEqual(totals.activeCount, 2,
                       "both torrents are active globally despite the "
                       + "downloading-only filter")
        // 2148 B/s = 2.097... KiB/s -> "2.1 KB/s".
        XCTAssertEqual(totals.downSpeedText, "↓ 1.5 KB/s")
        XCTAssertEqual(totals.upSpeedText, "↑ 2.1 KB/s")
        XCTAssertEqual(totals.activeText, "2 active torrents")
    }

    @MainActor
    func testEmptyListStateSeamUsesRealDerivedCounts() async throws {
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        XCTAssertEqual(vm.emptyListState, .libraryEmpty)

        let gamma = try await vm.addMagnet(link: "magnet:?xt=urn:btih:g&dn=gamma")
        engine.fakeTorrent(gamma)?.setStatus(
            makeFakeStatus(name: "gamma", progress: 0.5, state: .downloading))
        await vm.refreshStatuses()
        XCTAssertNil(vm.emptyListState,
                     "a visible row means no empty-state chrome")

        vm.setNameFilter("zzz-no-match")
        XCTAssertEqual(vm.emptyListState, .noFilterMatch,
                       "rows non-empty + visible empty must be noFilterMatch")

        vm.setNameFilter("")
        XCTAssertNil(vm.emptyListState)
    }
}