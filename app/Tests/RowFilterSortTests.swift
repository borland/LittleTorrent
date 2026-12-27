import XCTest
@testable import LittleTorrent

// The filter/sort pipeline is PURE logic — RowFilter/RowSorting are
// engine-less, state-less functions; the view-model-level checks drive the
// in-memory FakeEngine (no libtorrent, no bridge, no window).
//
// Test isolation: the ONE UserDefaults-touching test (the write-through
// check) uses an ephemeral `UserDefaults(suiteName:)` suite — never
// `.standard` (the hosted run launches the real app; `.standard` writes
// would pollute the real preferences domain).
//
// Invariant: filtering/sorting derive `visibleRows` ONLY — `rows` itself
// is never mutated, so AE list/count (which read `rows`) keep listing the
// session's torrents unfiltered.

final class RowFilterSortTests: XCTestCase {

    private let savePath = URL(fileURLWithPath: "/tmp/lt-xctest-filtersort")

    private func makeRow(
        id: TorrentID = "row", name: String = "test1",
        progress: Double = 0.0, state: TorrentState? = nil
    ) -> TorrentRow {
        TorrentRow(id: id, name: name, progress: progress, state: state)
    }

    // MARK: name filter (pure)

    func testEmptyQueryMatchesAllRows() {
        XCTAssertTrue(RowFilter.matchesName(makeRow(name: "test1"), query: ""))
        XCTAssertTrue(RowFilter.matchesName(makeRow(name: ""), query: ""))
    }

    func testNameFilterIsCaseInsensitiveSubstring() {
        let row = makeRow(name: "AlphaBeta")
        XCTAssertTrue(RowFilter.matchesName(row, query: "alph"), "lowercase query")
        XCTAssertTrue(RowFilter.matchesName(row, query: "BETA"), "uppercase query")
        XCTAssertTrue(RowFilter.matchesName(row, query: "haB"), "mixed case")
    }

    func testNameFilterNoMatchDropsRow() {
        XCTAssertFalse(RowFilter.matchesName(makeRow(name: "test1"), query: "test2"))
        XCTAssertFalse(RowFilter.matchesName(makeRow(name: "test1"), query: "es2"),
                       "a non-contiguous substring is not a substring match")
    }

    func testNameFilterMatchesFallbackDisplayName() {
        // The filter matches the DISPLAYED name — the metadata fallback
        // included.
        let row = makeRow(name: "")
        XCTAssertTrue(RowFilter.matchesName(row, query: "fetching"))
        XCTAssertTrue(RowFilter.matchesName(row, query: "METADATA"))
        XCTAssertFalse(RowFilter.matchesName(row, query: "test"))
    }

    // MARK: status filter (pure — consumes the shared mapping, never duplicates it)

    func testStatusFilterNilStateMatchesOnlyAll() {
        // A nil state (no refresh has observed one yet) matches ONLY .all
        // — treating nil as paused/queued/active would encode a guess.
        let nilRow = makeRow(name: "x", state: nil)
        XCTAssertTrue(RowFilter.matchesStatus(nilRow, filter: .all))
        for filter in [TorrentStatusFilter.active, .downloading, .seeding, .paused,
                       .queued, .stopped, .checking, .fetchingMetadata] {
            XCTAssertFalse(RowFilter.matchesStatus(nilRow, filter: filter),
                           "\(filter) must not match a nil state")
        }

        // TorrentStatusFilter.matches(_:) consumed, not duplicated:
        // .checking covers .checkingResumeData; .active rides
        // isActive; .stopped matches ONLY .stopped.
        XCTAssertTrue(RowFilter.matchesStatus(
            makeRow(name: "x", state: .checkingResumeData), filter: .checking))
        XCTAssertTrue(RowFilter.matchesStatus(
            makeRow(name: "x", state: .moving), filter: .active))
        XCTAssertFalse(RowFilter.matchesStatus(
            makeRow(name: "x", state: .seeding), filter: .downloading))
        XCTAssertTrue(RowFilter.matchesStatus(
            makeRow(name: "x", state: .stopped), filter: .stopped))
        XCTAssertFalse(RowFilter.matchesStatus(
            makeRow(name: "x", state: .stopped), filter: .active))
        XCTAssertFalse(RowFilter.matchesStatus(
            makeRow(name: "x", state: .paused), filter: .stopped))
    }

    // MARK: sort (pure)

    func testSortNonePreservesAddOrder() {
        let rows = [
            makeRow(id: "c", name: "charlie"),
            makeRow(id: "a", name: "alpha"),
            makeRow(id: "b", name: "bravo"),
        ]
        XCTAssertEqual(RowSorting.sorted(rows, by: .none).map { $0.id }, ["c", "a", "b"],
                       ".none must preserve add order (the default)")
    }

    func testSortByNameCaseInsensitiveAscending() {
        let rows = [
            makeRow(id: "b", name: "bravo"),
            makeRow(id: "a", name: "Alpha"),
            makeRow(id: "c", name: "charlie"),
        ]
        XCTAssertEqual(RowSorting.sorted(rows, by: .name).map { $0.name },
                       ["Alpha", "bravo", "charlie"])
    }

    func testSortByProgressDescending() {
        let rows = [
            makeRow(id: "a", name: "a", progress: 0.2),
            makeRow(id: "b", name: "b", progress: 0.9),
            makeRow(id: "c", name: "c", progress: 0.5),
        ]
        XCTAssertEqual(RowSorting.sorted(rows, by: .progress).map { $0.id }, ["b", "c", "a"],
                       ".progress must sort DESCENDING")
    }

    func testSortByStateLabelNilFirst() {
        let rows = [
            makeRow(id: "s", name: "s", state: .seeding),
            makeRow(id: "n", name: "n", state: nil),
            makeRow(id: "d", name: "d", state: .downloading),
            makeRow(id: "p", name: "p", state: .paused),
            makeRow(id: "st", name: "st", state: .stopped),
        ]
        // Labels ascending, no special-casing of any state; a NIL state
        // (no fact observed yet) sorts FIRST — the documented rule in
        // RowSorting.sorted.
        XCTAssertEqual(RowSorting.sorted(rows, by: .state).map { $0.id },
                       ["n", "d", "p", "s", "st"])
    }

    func testSortIsStableOnTies() {
        // Equal keys keep add order — Swift's sorted(by:) is stable; the
        // tie-breaking is therefore deterministic (pinned here).
        let byName = [
            makeRow(id: "z", name: "same"),
            makeRow(id: "a", name: "SAME"),
            makeRow(id: "m", name: "Same"),
        ]
        XCTAssertEqual(RowSorting.sorted(byName, by: .name).map { $0.id }, ["z", "a", "m"],
                       "case-equal names must keep add order")
        let byProgress = [
            makeRow(id: "z", name: "z", progress: 0.5),
            makeRow(id: "a", name: "a", progress: 0.5),
        ]
        XCTAssertEqual(RowSorting.sorted(byProgress, by: .progress).map { $0.id }, ["z", "a"],
                       "equal progress must keep add order")
    }

    // MARK: visibleRows composition (view model)

    @MainActor
    func testVisibleRowsAppliesFilterThenSort() async throws {
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        let beta = try await vm.addMagnet(link: "magnet:?xt=urn:btih:b&dn=beta")
        let alpha = try await vm.addMagnet(link: "magnet:?xt=urn:btih:a&dn=Alpha")
        let gamma = try await vm.addMagnet(link: "magnet:?xt=urn:btih:g&dn=gamma")
        engine.fakeTorrent(beta)?.setStatus(
            makeFakeStatus(name: "beta", progress: 0.2, state: .downloading))
        engine.fakeTorrent(alpha)?.setStatus(
            makeFakeStatus(name: "Alpha", progress: 0.9, state: .seeding))
        engine.fakeTorrent(gamma)?.setStatus(
            makeFakeStatus(name: "gamma", progress: 0.5, state: .paused))
        await vm.refreshStatuses()

        // Defaults: add order, unfiltered.
        XCTAssertEqual(vm.visibleRows.map { $0.name }, ["beta", "Alpha", "gamma"])

        vm.setNameFilter("ALPH")
        XCTAssertEqual(vm.visibleRows.map { $0.name }, ["Alpha"])

        vm.setNameFilter("")
        vm.setStatusFilter(.downloading)
        XCTAssertEqual(vm.visibleRows.map { $0.name }, ["beta"])

        vm.setStatusFilter(.all)
        vm.setRowSort(.name)
        XCTAssertEqual(vm.visibleRows.map { $0.name }, ["Alpha", "beta", "gamma"])

        vm.setRowSort(.progress)
        XCTAssertEqual(vm.visibleRows.map { $0.name }, ["Alpha", "gamma", "beta"])

        vm.setRowSort(.state)
        XCTAssertEqual(vm.visibleRows.map { $0.name }, ["beta", "gamma", "Alpha"])

        // COMPOSITION: .active keeps the isActive rows, drops the paused
        // one; .progress then orders most-progressed first.
        vm.setNameFilter("")
        vm.setStatusFilter(.active)
        vm.setRowSort(.progress)
        XCTAssertEqual(vm.visibleRows.map { $0.name }, ["Alpha", "beta"])
    }

    @MainActor
    func testFilteringNeverMutatesRows() async throws {
        // The invariant: filtering/sorting derive visibleRows ONLY. AE
        // list/count read `rows` and must keep listing the session's
        // torrents UNFILTERED, in add order.
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        let id1 = try await vm.addMagnet(link: "magnet:?xt=urn:btih:1&dn=one")
        let id2 = try await vm.addMagnet(link: "magnet:?xt=urn:btih:2&dn=two")
        engine.fakeTorrent(id1)?.setStatus(
            makeFakeStatus(name: "one", progress: 0.1, state: .downloading))
        engine.fakeTorrent(id2)?.setStatus(
            makeFakeStatus(name: "two", progress: 0.9, state: .seeding))
        await vm.refreshStatuses()

        let rowsBefore = vm.rows
        XCTAssertEqual(rowsBefore.count, 2)

        // Drive every filter/sort knob, reading visibleRows between changes.
        vm.setNameFilter("two")
        vm.setStatusFilter(.seeding)
        vm.setRowSort(.progress)
        XCTAssertEqual(vm.visibleRows.map { $0.id }, [id2], "the filter must apply")
        vm.setRowSort(.name)
        _ = vm.visibleRows
        vm.setNameFilter("")
        vm.setStatusFilter(.all)
        _ = vm.visibleRows

        XCTAssertEqual(vm.rows.count, 2, "filtering/sorting must NEVER mutate rows")
        XCTAssertEqual(vm.rows.map { $0.id }, rowsBefore.map { $0.id },
                       "add order must survive filtering")
        XCTAssertEqual(vm.rows.map { $0.name }, ["one", "two"])
    }

    @MainActor
    func testJustAddedNilStateRowVanishesFromNonAllFiltersUntilRefresh() async throws {
        // A just-added row (state nil — no refresh has observed one)
        // matches ONLY .all, even when the engine's stored status would
        // match another bucket. Vanishing from every non-All filter until
        // the first refresh is correct behavior, not a bug.
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:1&dn=one")

        vm.setStatusFilter(.queued) // FakeEngine's stored status IS .queued ...
        XCTAssertTrue(vm.visibleRows.isEmpty,
                      "a nil-state row matches ONLY .all (the row's state is nil, not the engine's)")
        XCTAssertEqual(vm.rows.count, 1, "the row itself must survive (resolution 7)")

        vm.setStatusFilter(.all)
        XCTAssertEqual(vm.visibleRows.count, 1)

        await vm.refreshStatuses() // the row now observes .queued ...
        vm.setStatusFilter(.queued)
        XCTAssertEqual(vm.visibleRows.map { $0.id }, [id],
                       "after a refresh observes the state, the bucket matches")
    }

    // MARK: seed + write-through (ephemeral UserDefaults — never .standard)

    @MainActor
    func testFilterSortStateSeedsFromPreferencesAndWritesThrough() async throws {
        let suiteName = "com.littorrent.tests.filter-write-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)
        // A nil suite means the daemon rejected the name — fail loudly
        // rather than skip silently.
        XCTAssertNotNil(defaults, "ephemeral suite \(suiteName) could not be created")
        defer {
            defaults?.removePersistentDomain(forName: suiteName)
            Thread.sleep(forTimeInterval: 0.15)
            let plist = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suiteName).plist")
            try? FileManager.default.removeItem(at: plist)
        }
        let store = PreferencesStore(defaults: defaults!)
        let seeded = AppPreferences(
            saveLocation: .folder(URL(fileURLWithPath: "/tmp/seeded-folder")),
            nameFilter: "seeded", statusFilter: .seeding, rowSort: .name)
        // Seed the STORE too: the bootstrap seeds the view model FROM the
        // store's loaded state, and the merge-on-write setters load the
        // store's CURRENT state on every write — the store, not the view
        // model's copy, is the source of truth. The cross-holder clobber
        // this prevents is pinned by PreferencesCompositionTests.
        store.save(seeded)
        let engine = FakeEngine()
        // The convenience init(engine:savePath:) takes no preferences; this
        // test needs the seeded/store form.
        let vm = TorrentListViewModel(engine: engine, savePathProvider: { self.savePath },
                                      preferences: seeded, preferencesStore: store)

        // Seeded from the injected AppPreferences...
        XCTAssertEqual(vm.nameFilter, "seeded")
        XCTAssertEqual(vm.statusFilter, .seeding)
        XCTAssertEqual(vm.rowSort, .name)

        // ...and the setters write through (merge-on-write): each write
        // loads the store's current state and applies only the one owned
        // field. saveLocation is untouched — the view model never writes it.
        vm.setNameFilter("changed")
        vm.setStatusFilter(.paused)
        vm.setRowSort(.progress)
        let reader = PreferencesStore(defaults: UserDefaults(suiteName: suiteName)!)
        let persisted = reader.load()
        XCTAssertEqual(persisted.nameFilter, "changed", "setNameFilter must write through")
        XCTAssertEqual(persisted.statusFilter, .paused, "setStatusFilter must write through")
        XCTAssertEqual(persisted.rowSort, .progress, "setRowSort must write through")
        XCTAssertEqual(persisted.saveLocation, seeded.saveLocation,
                       "the write-through must not clobber saveLocation")
    }
}