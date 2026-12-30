// LittleTorrent — app layer: torrent list view model.
//
// Boundary discipline: this must never name a bridge type — only
// EngineLibtorrent/ touches the bridge. The view model depends ONLY on the
// TorrentEngine protocol (constructor-injected), never the concrete engine,
// and only on the frozen value types in Engine/.
//
// Design facts:
//  - Rows carry RAW FACTS only (id, name, progress, state); presentation
//    fields (labels, progress text, row enablement) live in
//    RowPresentation.swift.
//  - Add failures throw and create NO row; remove failures propagate and
//    KEEP the row. `rows` changes only after the engine accepts the add or
//    confirms the removal.
//  - Engine events are WAKE-UPS only: the handler triggers a refresh pass,
//    and the actions + refresh passes are the source of truth. That keeps
//    the model testable and immune to the missing `torrentRemoved` event —
//    the UI is the only remover and drops its own row on a successful
//    remove.
//  - `Torrent.status()` THROWS on a removed torrent. A removal racing a
//    refresh tick is normal, not an error to surface: the membership check
//    drops vanished rows, and a status throw on a torrent still in the
//    session snapshot leaves the row unchanged so a later pass can re-read
//    it.
//  - The save path is resolved AT ADD TIME via the injected
//    `savePathProvider` (never cached at init); an explicit per-add
//    `savePath:` argument overrides it. "Ask each time" is honored ONLY in
//    the GUI interactive path — a synchronous AppleEvent handler must never
//    present a modal panel.
//  - Filtering/sorting derive `visibleRows` ONLY — `rows` itself is never
//    mutated by them (AE list/count read `rows` unfiltered). A nil row
//    state matches ONLY `.all` — a just-added row vanishes from every
//    non-All filter until the first refresh; that's documented behavior,
//    not a bug.
//  - Library persistence: an optional injected `TorrentLibraryStore`
//    (nil = off, pure tests). Every add/remove/state mutation is mirrored
//    to it and `restoreLibrary()` re-adds the persisted list at launch.
//  - Bulk `start(ids:)` / `stop(ids:)` / `pause(ids:)` /
//    `forceStart(ids:)` / `moveToTop(ids:)` /
//    `remove(ids:deleteFiles:)` are fail-fast loops
//    over the single-id methods (an empty id list is a successful no-op;
//    on a failure the ids before it have already been applied and the
//    ones after it are NOT processed).
//
// 🔴 PAUSE/STOP SEMANTICS — the soft/hard distinction lives where the
// user reads it:
//  - `pause(id:)` = `setAutoManage(false)` THEN `pause()`. The order is
//    load-bearing: a bare `pause()` leaves `auto_managed` set, so the state
//    still reads `.queued` and libtorrent's queue manager is entitled to
//    un-pause it. Only auto-managed, error-free torrents ever enter the
//    queue manager's lists (torrent.cpp `update_state_list`), so clearing
//    auto-manage first takes the torrent out of those lists and the pause
//    sticks until the user acts. Do not "simplify" this to a bare
//    `pause()`.
//  - `stop(id:)` = app-level Stopped: `saveResumeData()` — the engine
//    persists the blob to the resume directory BEFORE the call returns —
//    THEN `removeTorrent(id:, deleteFiles: false)`. Stopped is the app's
//    own fact: libtorrent has no stopped state. FILES ARE NEVER DELETED by
//    Stop; progress survives through the saved blob. A failed blob save
//    throws and NOTHING is removed (removing without the save would
//    silently lose progress made since the last blob); a failed removal
//    after a successful save also throws, with the blob safely on disk and
//    the torrent still in the engine — retry-safe. Stop on an
//    already-stopped row is an idempotent no-op.
//  - `start(id:)` on a Stopped row re-adds from the record (source +
//    resume blob, `paused: false`, then `resume()` enforcement — the
//    bridge ORs a blob's paused flag on re-add and never clears it).
//  - `forceStart(id:)` = run a QUEUED torrent NOW even at/over the queue
//    limit: `setAutoManage(false)` THEN `resume()`. libtorrent 2.x has no
//    `force_start` handle method (the vendored 2.1.3 source carries no
//    trace of it — the simulation suite's `force_started` test defines the
//    state as "not auto-managed and not paused"), so force start is a
//    COMPOSITION of the frozen protocol's own queueing members, not a new
//    engine surface. The auto-manage-first order is the same discipline as
//    pause's: clearing auto-manage takes the torrent out of the queue
//    manager's lists (torrent.cpp `auto_managed` -> `update_state_list`),
//    so the manager's recalculation cannot re-pause it after the resume.
//    Force start PERSISTS across an app restart (the record mirror
//    paused=false/autoManaged=false/forceStarted=true is exactly what
//    restoreLibrary re-applies, and the restart does NOT consume the
//    marker). Stop preserves the marker; an explicit Start on the stopped
//    row CONSUMES it and restores the NORMAL queue-managed state
//    (setAutoManage(true)+resume) — bullet 2. A user-paused torrent never
//    carries the marker (Pause clears it), so its Stop->Start is never
//    re-queued.
//  - `remove(id:)` on a Stopped row skips the engine call (there is no
//    engine membership to remove) and drops the record + blob; the
//    deleteFiles case is an honest documented limitation (see the method).
// Both pause and stop have a load-bearing internal order (auto-manage OFF
// before pause, else the state reads `.queued`; blob save before removal,
// else progress is lost). Do not "simplify" either.

import Combine
import Foundation

// MARK: - Errors

/// The view model never names an engine-implementation error type (boundary
/// discipline) — its own failures are typed here.
enum TorrentListError: Error {
    /// `start`/`stop`/`pause` (single-id and bulk forms) addressed a torrent
    /// the session does not know.
    case unknownTorrent(TorrentID)
    /// `start(id:)` on a STOPPED row could not RE-ADD it: both the
    /// blob-carrying and the blob-less add attempts failed (the row stays
    /// Stopped; nothing changed engine-side). Distinct from
    /// `unknownTorrent` — the row and its record EXIST; the engine refused
    /// the add.
    case reAddFailed(TorrentID)
}

// MARK: - Row

/// One row of the torrent list: raw engine facts, nothing derived.
///
/// The rate/peer fields default to 0 so older memberwise construction
/// sites keep compiling. Like `progress`'s 0.0 default, 0 means "no
/// refresh pass has observed a value yet" OR "the engine reports zero" —
/// the row model does not distinguish the two.
struct TorrentRow: Identifiable, Equatable {
    /// Engine-owned torrent id (lowercase-hex info-hash string).
    var id: TorrentID
    /// Torrent name from metadata; empty while metadata has not been
    /// fetched yet (`TorrentStatus.name` is `""` then).
    var name: String
    /// Fraction of wanted data present, 0.0 ... 1.0
    /// (`TorrentStatus.progress`).
    var progress: Double
    /// Current lifecycle state, or `nil` until a refresh pass has observed
    /// one (a row created by a successful add has no status facts yet).
    var state: TorrentState?
    /// Current download speed in bytes/second (`TorrentStatus.downloadRate`);
    /// 0 until a refresh pass has observed one.
    var downloadRate: Int = 0
    /// Current upload speed in bytes/second (`TorrentStatus.uploadRate`);
    /// 0 until a refresh pass has observed one.
    var uploadRate: Int = 0
    /// Peers currently connected (`TorrentStatus.peerCount`); 0 until a
    /// refresh pass has observed one.
    var peerCount: Int = 0
    /// Of the connected peers, the ones that are seeds
    /// (`TorrentStatus.seedCount` — a SUBSET of `peerCount`); 0 until a
    /// refresh pass has observed one.
    var seedCount: Int = 0
    /// The directory the torrent's files live in. Seeded at append time
    /// from the same `TorrentAddOptions.savePath` the engine was given,
    /// then kept fresh by the refresh pass — the engine's `savePath` is
    /// the source of truth. `nil` means "not known" (test-constructed
    /// rows); `RevealInFinder.isEnabled` derives its nil case from
    /// exactly this.
    var savePath: URL? = nil
}

// MARK: - View model

/// `@MainActor` throughout: the engine's event handler is a `@MainActor`
/// closure and progress is polled, never evented, so every mutation of
/// `rows` happens on the main actor.
@MainActor
final class TorrentListViewModel: ObservableObject {
    /// The list, in add order.
    @Published private(set) var rows: [TorrentRow] = []

    /// The selected torrent ids; the view binds it to the List's
    /// selection. PRUNED to surviving rows whenever a row leaves the model
    /// — a successful `remove` or a torrent that vanished at a refresh
    /// pass — so a bulk action can never address a stale id.
    @Published private(set) var selection: Set<TorrentID> = []

    /// Replaces the selection. Called by the view's List-selection binding;
    /// no pruning here (the platform list only ever selects visible rows —
    /// the model prunes on its own removal/vanish paths instead).
    func setSelection(_ ids: Set<TorrentID>) {
        selection = ids
    }

    /// The engine — consumed strictly through the protocol.
    private let engine: any TorrentEngine
    /// Evaluated at ADD TIME inside add/addMagnet — never cached at init.
    /// An explicit per-add `savePath:` argument overrides it.
    private let savePathProvider: @MainActor () -> URL

    // MARK: Filter/sort state

    /// Case-insensitive substring filter on the display name; empty query
    /// matches all. Seeded from AppPreferences, written through to the
    /// PreferencesStore.
    @Published private(set) var nameFilter: String
    /// Status bucket filter; a nil row state matches ONLY `.all`.
    @Published private(set) var statusFilter: TorrentStatusFilter
    /// Row ordering (`.none` = add order — the default).
    @Published private(set) var rowSort: RowSort

    /// The VM's converged copy of the persisted preferences. The store —
    /// not this copy — is the source of truth: the VM owns ONLY the three
    /// filter/sort fields; `saveLocation` (owned by the preferences
    /// window) is never written from here. Filter/sort writes go through
    /// `writeThrough` (merge-on-write), so a `saveLocation` changed in the
    /// window is never clobbered.
    private var persistedPreferences: AppPreferences

    /// Optional — nil in pure tests (XCTest builds without a store).
    private let preferencesStore: PreferencesStore?

    /// The persisted torrent library: every add/remove/state mutation is
    /// mirrored here, and `restoreLibrary()` re-adds the persisted list at
    /// launch. Optional — nil disables library persistence; every hook
    /// below is a no-op on nil.
    private let libraryStore: TorrentLibraryStore?

    init(
        engine: any TorrentEngine,
        savePathProvider: @escaping @MainActor () -> URL,
        preferences: AppPreferences = AppPreferences(),
        preferencesStore: PreferencesStore? = nil,
        libraryStore: TorrentLibraryStore? = nil
    ) {
        self.engine = engine
        self.savePathProvider = savePathProvider
        self.persistedPreferences = preferences
        self.preferencesStore = preferencesStore
        self.libraryStore = libraryStore
        self.nameFilter = preferences.nameFilter
        self.statusFilter = preferences.statusFilter
        self.rowSort = preferences.rowSort
    }

    /// Convenience init: a constant save-path provider.
    convenience init(engine: any TorrentEngine, savePath: URL) {
        self.init(engine: engine, savePathProvider: { savePath })
    }

    /// Registers the engine event handler. Must be called once after the
    /// engine is running, before adding torrents. Events are wake-ups only
    /// — the handler ignores the payload and triggers a refresh pass.
    func attach() async {
        await engine.setEventHandler { [weak self] _ in
            // The Task hops the async refresh back onto the main actor; a
            // burst of events causes a burst of refresh passes —
            // idempotent by construction.
            Task { await self?.refreshStatuses() }
        }
    }

    // MARK: Adding

    /// Adds a torrent from `.torrent` file contents. The save path: the
    /// explicit `savePath:` argument wins, else the provider is evaluated
    /// now. Throws if the add fails — no row is created in that case.
    @discardableResult
    func add(torrentData: Data, savePath: URL? = nil) async throws -> TorrentID {
        let options = TorrentAddOptions(savePath: savePath ?? savePathProvider())
        let id = try await engine.addTorrent(data: torrentData, options: options)
        appendRow(id: id, savePath: options.savePath)
        // The record is written only after the engine accepted the add;
        // add-time state is the fresh-add defaults (not paused,
        // auto-managed).
        libraryStore?.upsert(TorrentLibraryRecord(
            id: id, source: .torrentFile(torrentData),
            savePath: options.savePath, name: "",
            paused: false, autoManaged: true))
        return id
    }

    /// Adds a magnet link. The row exists immediately with an empty name —
    /// `TorrentStatus.name` is `""` until metadata arrives, which may never
    /// happen without peers.
    @discardableResult
    func addMagnet(link: String, savePath: URL? = nil) async throws -> TorrentID {
        let options = TorrentAddOptions(savePath: savePath ?? savePathProvider())
        let id = try await engine.addMagnet(link: link, options: options)
        appendRow(id: id, savePath: options.savePath)
        // Same rule as `add`: written only after the engine accepted.
        libraryStore?.upsert(TorrentLibraryRecord(
            id: id, source: .magnet(link),
            savePath: options.savePath, name: "",
            paused: false, autoManaged: true))
        return id
    }

    /// Appends the row for a successfully accepted add/restore. Every
    /// caller knows the save path it handed the engine, so no row is ever
    /// appended without one (the nil case is for test-constructed rows).
    private func appendRow(id: TorrentID, savePath: URL) {
        guard !rows.contains(where: { $0.id == id }) else { return }
        rows.append(TorrentRow(id: id, name: "", progress: 0.0, state: nil,
                               savePath: savePath))
        // The fresh row's nil state is "unknown = ON", so adding into an
        // idle (or empty) library arms the timer here.
        updatePollGate()
    }

    // MARK: Removing

    /// Removes a torrent from the session and, on success, drops its row.
    ///
    /// A STOPPED row has no engine membership — the engine call is skipped
    /// there (it would throw `torrentNotFound`). DOCUMENTED LIMITATION:
    /// `deleteFiles: true` on a Stopped row CANNOT delete the files —
    /// enumerating them needs libtorrent's metadata, which Stop released.
    /// The files stay on disk (reported on stderr); the honest recovery is
    /// Start (re-add) → Remove & Delete Files.
    ///
    /// - Throws: if the removal fails — the row is KEPT in that case.
    func remove(id: TorrentID, deleteFiles: Bool) async throws {
        let isStopped = rows.contains { $0.id == id && $0.state == .stopped }
        if isStopped {
            if deleteFiles {
                TorrentLibraryStore.log(
                    "remove(id:) on stopped torrent \(id) with "
                    + "deleteFiles=true: the files CANNOT be deleted "
                    + "(enumerating them needs the engine's metadata, "
                    + "which Stop released) — they stay on disk; Start "
                    + "then Remove & Delete Files to delete them")
            }
        } else {
            try await engine.removeTorrent(id: id, deleteFiles: deleteFiles)
        }
        rows.removeAll { $0.id == id }
        // A removed torrent cannot stay selected.
        selection.remove(id)
        // An all-held (paused/stopped) remainder switches the timer OFF.
        updatePollGate()
        // Record and resume blob go together: a removed torrent must not
        // come back on the next launch. Only after the engine confirmed
        // (or, for a stopped row, after the skip above).
        libraryStore?.remove(id: id)
    }

    // MARK: Bulk actions

    /// Applies `start(id:)` to every id, in order — the whole selection.
    ///
    /// Fail-fast: an empty list is a successful no-op; the first failure
    /// propagates (ids before it are already applied — start is idempotent
    /// enough that a partial application is not destructive), and the ids
    /// after it are NOT processed.
    func start(ids: [TorrentID]) async throws {
        for id in ids { try await start(id: id) }
    }

    /// Applies `stop(id:)` to every id, in order — same fail-fast contract
    /// as `start(ids:)`.
    func stop(ids: [TorrentID]) async throws {
        for id in ids { try await stop(id: id) }
    }

    /// Applies `pause(id:)` to every id, in order — same fail-fast
    /// contract as `start(ids:)`.
    func pause(ids: [TorrentID]) async throws {
        for id in ids { try await pause(id: id) }
    }

    /// Applies `forceStart(id:)` to every id, in order — same fail-fast
    /// contract as `start(ids:)`.
    func forceStart(ids: [TorrentID]) async throws {
        for id in ids { try await forceStart(id: id) }
    }

    /// Applies `moveToTop(id:)` to every id, in order — same fail-fast
    /// contract as `start(ids:)`.
    func moveToTop(ids: [TorrentID]) async throws {
        for id in ids { try await moveToTop(id: id) }
    }

    /// Applies `remove(id:deleteFiles:)` to every id, in order — the whole
    /// selection's rows are dropped as each removal succeeds (a mid-list
    /// failure leaves the already-removed rows gone and the rest present,
    /// mirroring the single-remove contract).
    func remove(ids: [TorrentID], deleteFiles: Bool) async throws {
        for id in ids { try await remove(id: id, deleteFiles: deleteFiles) }
    }

    // MARK: Filter/sort setters

    /// Sets the name filter: publishes AND writes through to the injected
    /// PreferencesStore (merge-on-write — see `writeThrough`; a nil store
    /// is a no-op persist — pure tests).
    func setNameFilter(_ value: String) {
        nameFilter = value
        writeThrough { $0.nameFilter = value }
    }

    /// Sets the status bucket filter: publishes AND writes through (same
    /// contract as `setNameFilter`).
    func setStatusFilter(_ value: TorrentStatusFilter) {
        statusFilter = value
        writeThrough { $0.statusFilter = value }
    }

    /// Sets the row ordering: publishes AND writes through (same contract
    /// as `setNameFilter`).
    func setRowSort(_ value: RowSort) {
        rowSort = value
        writeThrough { $0.rowSort = value }
    }

    /// Merge-on-write: load the store's CURRENT state, apply only the
    /// owned field, save the merged result, and refresh
    /// `persistedPreferences` from it — a `saveLocation` changed via the
    /// preferences window is never clobbered by this write. Both holders
    /// are @MainActor, so the load-apply-save sequence is atomic.
    private func writeThrough(_ apply: (inout AppPreferences) -> Void) {
        guard let store = preferencesStore else {
            // Nil store (pure tests): publish-only; keep the local copy
            // in sync for hygiene.
            apply(&persistedPreferences)
            return
        }
        var current = store.load()
        apply(&current)
        store.save(current)
        persistedPreferences = current
    }

    // MARK: Derived visible rows

    /// The rows to DISPLAY: name filter AND status filter, then a stable
    /// sort. The matching/sort functions are pure (RowFilterSort.swift).
    ///
    /// 🔴 `rows` itself is NEVER mutated here: AE `list`/`count` read
    /// `rows` unfiltered, so the display filters can't change what those
    /// report.
    var visibleRows: [TorrentRow] {
        let filtered = rows.filter { row in
            RowFilter.matchesName(row, query: nameFilter)
                && RowFilter.matchesStatus(row, filter: statusFilter)
        }
        return RowSorting.sorted(filtered, by: rowSort)
    }

    // MARK: Global library totals + empty-state classification

    /// 🔴 GLOBAL STATE — the status bar and the dock badge must show the
    /// GLOBAL library state, irrespective of filters. This seam reads
    /// `rows` — the FULL library — and NEVER `visibleRows`. The name is
    /// deliberate (`globalTotals`, not `totals`) so nobody mistakes it for
    /// a per-view computation; both consumers (TorrentListView's footer,
    /// DockBadge's overlay) ride this one seam — no parallel totals math.
    var globalTotals: LibraryTotals {
        LibraryAggregates.totals(for: rows)
    }

    /// Which empty-state chrome the list shows, or nil when the visible
    /// list has content: `.libraryEmpty` (nothing added yet) vs
    /// `.noFilterMatch` (filters hide every torrent). The view renders the
    /// matching ContentUnavailableView; it holds no classification logic.
    var emptyListState: EmptyListState? {
        EmptyListState.classify(
            rowsCount: rows.count, visibleCount: visibleRows.count)
    }

    // MARK: Start / stop / pause

    /// Starts a torrent. Two paths:
    ///  - the torrent is IN the engine: `resume()`;
    ///  - the row is STOPPED (no engine membership): RE-ADD from the
    ///    library record — persisted source + the engine's saved resume
    ///    blob, `paused: false`, then `resume()` enforcement (the bridge
    ///    ORs a blob's paused flag on re-add and never clears it, so a
    ///    blob saved while paused would otherwise override the user's
    ///    start intent). The blob-less retry guards against a stale or
    ///    corrupt blob. The row's state returns to `nil` (unknown = poll
    ///    ON) so the next refresh pass repopulates it.
    ///
    ///    The durable `forceStarted` marker decides auto-manage here: if
    ///    the record carries it, the re-add restores the NORMAL
    ///    queue-managed state (`setAutoManage(true)` + `resume()`, marker
    ///    CONSUMED) — bullet 2: under the limit it simply runs, over the
    ///    limit the queue manager re-queues it by download order. If not,
    ///    the re-add is `resume()` ONLY: a user-PAUSED torrent carries the
    ///    same `autoManaged == false` but no marker, and re-issuing
    ///    auto-manage would silently re-queue the deliberate hold.
    ///
    /// - Throws: `TorrentListError.unknownTorrent` if the id addresses
    ///   nothing — neither an engine torrent nor a stopped ROW with a
    ///   persisted record. Or whatever the engine throws.
    func start(id: TorrentID) async throws {
        if let torrent = await engine.torrent(id: id) {
            try await torrent.resume()
            // Mirror the start intent immediately, so an unclean exit
            // before the next quit-path snapshot still restores it as
            // running.
            updateLibraryRecord(id: id) { $0.paused = false }
            return
        }
        // No engine handle: the stopped-row re-add path — or an unknown id.
        guard rows.contains(where: { $0.id == id && $0.state == .stopped }),
              let store = libraryStore,
              let record = store.load().first(where: { $0.id == id }),
              record.stopped
        else {
            throw TorrentListError.unknownTorrent(id)
        }
        guard let reAddedID = await reAddRecordToEngine(record, paused: false)
        else {
            // Both adds failed: the row stays Stopped and the record
            // stays stopped; the failure propagates.
            throw TorrentListError.reAddFailed(id)
        }
        // Enforce running: the re-add options say paused:false, but a
        // paused-flagged blob is ORed in. Auto-manage is re-issued ONLY
        // when the durable forceStarted marker is set — that is bullet
        // 2's restore-to-normal: queue-managed again, running if under
        // the limit, re-queued by download order if over. A user-paused
        // torrent carries the SAME `autoManaged == false` but NOT the
        // marker, so its resume()-only path never silently re-queues the
        // deliberate hold.
        if let torrent = await engine.torrent(id: reAddedID) {
            if record.forceStarted {
                try? await torrent.setAutoManage(true)
            }
            try? await torrent.resume()
        }
        // The row is live in the engine again: state returns to unknown
        // (nil = poll ON; the next pass populates), name/progress keep
        // their last-observed facts, rates/peers stay at the honest zeros
        // Stop left them.
        if let index = rows.firstIndex(where: { $0.id == id }) {
            rows[index].state = nil
            rows[index].downloadRate = 0
            rows[index].uploadRate = 0
            rows[index].peerCount = 0
            rows[index].seedCount = 0
        }
        updatePollGate()
        // Library persistence: the record leaves the stopped state the
        // moment the re-add lands, and CONSUMES the forceStarted marker
        // (bullet 2's restore is an explicit Start, never a restart).
        // `autoManaged` flips on only when the enforcement above restored
        // it — the record must say what the engine now is, and a
        // non-force-started torrent keeps Stop's as-is value.
        updateLibraryRecord(id: id) {
            $0.stopped = false
            $0.paused = false
            if record.forceStarted { $0.autoManaged = true }
            $0.forceStarted = false
        }
    }

    /// Stops a torrent: app-level STOPPED. Sequence (each order
    /// load-bearing — see the file header):
    ///  1. `saveResumeData()` — the engine persists the blob to the resume
    ///     directory BEFORE this call returns, so progress survives the
    ///     removal that follows. A FAILED save THROWS and NOTHING is
    ///     removed: removing without the save would silently lose every
    ///     piece downloaded since the last blob.
    ///  2. `removeTorrent(id:, deleteFiles: false)` — the torrent leaves
    ///     the engine's view; the FILES stay on disk. A failed removal also
    ///     throws, with the blob safely persisted and the torrent still in
    ///     the engine: retry-safe.
    ///  3. The row shows `.stopped` with honest-zero rates/peers; the
    ///     record is mirrored `stopped=true, paused=true` (`autoManaged`
    ///     is meaningless without engine presence — kept as-is, not
    ///     invented).
    ///
    /// Stop on an already-stopped row is an idempotent NO-OP.
    ///
    /// - Throws: `TorrentListError.unknownTorrent` if the session does not
    ///   know the id (and the row is not stopped), or whatever the engine
    ///   throws from the save/remove.
    func stop(id: TorrentID) async throws {
        // Idempotent no-op on an already-stopped row (no engine calls, no
        // record write — nothing changed).
        if let row = rows.first(where: { $0.id == id }), row.state == .stopped {
            return
        }
        guard let torrent = await engine.torrent(id: id) else {
            throw TorrentListError.unknownTorrent(id)
        }
        // Capture the row's facts BEFORE the awaits: a refresh pass can
        // observe the post-removal absence while this function is still
        // suspended (the row is not yet `.stopped`, so the phase-2 stopped
        // guards do not cover it) and drop it — losing it from the UI while
        // the record stays. Step 3 re-appends from this capture if that
        // happened (self-healing).
        let priorRow = rows.first(where: { $0.id == id })
        // 1. Blob save FIRST — the ordering that keeps progress. The
        //    returned blob is deliberately unused; the disk write is the
        //    point.
        _ = try await torrent.saveResumeData()
        // 2. Remove from the engine, files stay.
        try await engine.removeTorrent(id: id, deleteFiles: false)
        // 3. Row + record — synchronous: no await between the removal's
        //    success and these writes, so the main actor keeps them atomic.
        if let index = rows.firstIndex(where: { $0.id == id }) {
            rows[index].state = .stopped
            rows[index].downloadRate = 0
            rows[index].uploadRate = 0
            rows[index].peerCount = 0
            rows[index].seedCount = 0
        } else if let prior = priorRow {
            // Dropped mid-pass by a refresh that saw the removal but not
            // yet this write: re-append from the capture (name/progress/
            // savePath remain true; rates fall back to the fresh-row
            // zeros). The savePath fallback keeps appendRow's "no row
            // without a save path" contract for the path-less nil case.
            appendRow(id: id, savePath: prior.savePath ?? savePathProvider())
            if let index = rows.firstIndex(where: { $0.id == id }) {
                rows[index] = TorrentRow(
                    id: prior.id, name: prior.name, progress: prior.progress,
                    state: .stopped, savePath: prior.savePath)
            }
        }
        updatePollGate()
        updateLibraryRecord(id: id) {
            $0.stopped = true
            $0.paused = true
        }
    }

    /// Pauses a torrent: `setAutoManage(false)` THEN `pause()` — in that
    /// order.
    ///
    /// Why not a bare `pause()`: it sets the paused flag but leaves
    /// `auto_managed` alone, so a freshly added (auto-managed) torrent's
    /// state still reads `.queued` and libtorrent's queue manager is
    /// entitled to un-pause it. Clearing auto-manage first takes the
    /// torrent out of the queue manager's lists (only auto-managed
    /// torrents enter them), so the pause sticks and reads `.paused` until
    /// the user acts. Do NOT "simplify" this to a bare `pause()`.
    ///
    /// - Throws: `TorrentListError.unknownTorrent` if the session does not
    ///   know the id (a STOPPED row has no engine membership — the UI
    ///   disables pausing there), or whatever the engine throws.
    func pause(id: TorrentID) async throws {
        guard let torrent = await engine.torrent(id: id) else {
            throw TorrentListError.unknownTorrent(id)
        }
        try await torrent.setAutoManage(false)
        try await torrent.pause()
        // Mirror the pause intent immediately: paused AND out of the
        // queue manager's hands. A deliberate PAUSE supersedes any earlier
        // force start — the marker clears so a later Stop->Start does NOT
        // restore queue management over the user's hold.
        updateLibraryRecord(id: id) {
            $0.paused = true
            $0.autoManaged = false
            $0.forceStarted = false
        }
    }

    /// Force-starts a torrent: runs it NOW even at or over the session's
    /// queue limit — `setAutoManage(false)` THEN `resume()`, in that order.
    ///
    /// libtorrent 2.x has NO `force_start` handle method (the vendored
    /// 2.1.3 source carries no trace of it — the simulation suite's
    /// `force_started` test defines the state as "not auto-managed and not
    /// paused"), so force start is a COMPOSITION of the frozen `Torrent`
    /// protocol's own queueing members — no engine-surface addition:
    ///  - `setAutoManage(false)` takes the torrent out of the queue
    ///    manager's lists (only auto-managed, error-free torrents ever
    ///    enter them — torrent.cpp `auto_managed` -> `update_state_list`),
    ///    and the call itself fires the manager's recalculation
    ///    (`trigger_auto_manage`) — with the torrent already out of the
    ///    lists, the recalculation cannot re-pause it;
    ///  - `resume()` clears the queue manager's graceful pause and starts
    ///    the torrent, over the limit if need be.
    /// The ORDER is the same discipline as `pause(id:)`'s, mirrored:
    /// auto-manage FIRST. Resuming before clearing auto-manage would leave
    /// an over-limit torrent active AND auto-managed for a window — the
    /// next queue-manager recalculation (any torrent's state change, the
    /// 30 s auto-manage interval) could gracefully pause it, silently
    /// undoing the force.
    ///
    /// The enablement lives in the UI's derivation (`forceStartEnabled` —
    /// `.queued` only): a queued torrent is the one state where the limit
    /// is what holds it. This method itself is state-agnostic — it applies
    /// the sequence to whatever the engine holds.
    ///
    /// Persistence: the record mirror below (`paused=false,
    /// autoManaged=false`, `forceStarted=true`) is what `restoreLibrary`
    /// re-applies at launch (resume + setAutoManage(false)), so a plain
    /// app RESTART keeps the torrent force-started — the marker is NOT
    /// consumed by the restart path. Stop preserves the marker (bullet 1:
    /// Stop is the same as otherwise). An explicit Start on the stopped
    /// row then CONSUMES the marker and restores the NORMAL
    /// queue-managed state (bullet 2): under the limit it simply runs,
    /// over the limit the queue manager re-queues it by download order.
    /// A user-PAUSED torrent never carries the marker (Pause clears it),
    /// so its Stop->Start is never re-queued.
    ///
    /// - Throws: `TorrentListError.unknownTorrent` if the session does not
    ///   know the id (a STOPPED row has no engine membership — the UI
    ///   disables force start there), or whatever the engine throws.
    func forceStart(id: TorrentID) async throws {
        guard let torrent = await engine.torrent(id: id) else {
            throw TorrentListError.unknownTorrent(id)
        }
        try await torrent.setAutoManage(false)
        try await torrent.resume()
        // Mirror the intent immediately: running AND out of the queue
        // manager's hands — the pair restoreLibrary re-applies at launch —
        // plus the durable forceStarted marker: a restart re-applies the
        // same pair WITHOUT consuming the marker (only an explicit Start
        // on a stopped row restores normal, per the requirement), and
        // Stop->Start reads it to know the torrent was force-started.
        updateLibraryRecord(id: id) {
            $0.paused = false
            $0.autoManaged = false
            $0.forceStarted = true
        }
    }

    /// Moves a torrent to the TOP of the session's download queue:
    /// `moveQueuePosition(.top)` — the frozen protocol's own relative-move
    /// member, which the engine implements with libtorrent's
    /// `torrent_handle::queue_position_top()`. Verified against the
    /// vendored 2.1.3 source: `queue_position_top()` IS
    /// `queue_position_set(0)` (torrent_handle.cpp) — the torrent is
    /// inserted at index 0 of the session's download queue and every other
    /// torrent shifts back to make room (session_impl.cpp
    /// `set_queue_position`; the relative order of the others stays
    /// intact). Queue positions are 0-based contiguous indices — smaller =
    /// closer to the front — and the ONLY negative value libtorrent ever
    /// reports is -1 ("not in the queue": seeding/finished/removed);
    /// negative INPUT is rejected at the handle API, so -1 never means
    /// "front". The queue manager's recalculation partial-sorts the
    /// auto-managed downloaders BY position and hands out the free slots
    /// smallest-first, so position 0 is exactly "gets the next free slot"
    /// — it works at AND over the session's queue limit, which is the
    /// whole point of the feature.
    ///
    /// Why a queued torrent is the ONLY meaningful target (the enablement
    /// lives in the UI's derivation, `moveToTopEnabled` — `.queued` only,
    /// the same state Force Start reads): the manager's recalculation only
    /// considers AUTO-MANAGED torrents, so the move has a scheduling effect
    /// only on a torrent waiting in the queue. A hard-paused or
    /// force-started torrent keeps a position (paused torrents stay in the
    /// download queue) but the manager will never act on it — the move
    /// would be observably inert; an active torrent holds a slot; a stopped
    /// torrent has no engine membership. This method itself is
    /// state-agnostic — it applies the move to whatever the engine holds,
    /// the same contract `forceStart(id:)` carries.
    ///
    /// NO record mirror — and an honest LIMITATION, not an oversight:
    /// libtorrent does NOT persist queue positions (write_resume_data.cpp
    /// saves only the `auto_managed` flag; the resume blob carries no
    /// queue-position key), and on load every torrent is appended to the
    /// queue in ADD order (session_impl.cpp `add_torrent_impl`). So
    /// move-to-top is a RUNNING-SESSION operation: after a restart the
    /// manager re-derives order from add order and the move is gone. The
    /// record deliberately gains no field for it — storing an app-side copy
    /// would create a second source of truth for a fact the engine itself
    /// does not persist, and re-applying stored positions at restore would
    /// be the app re-implementing queue management. Same honesty discipline
    /// that keeps Stop's `autoManaged` as-is rather than inventing one.
    ///
    /// - Throws: `TorrentListError.unknownTorrent` if the session does not
    ///   know the id (a STOPPED row has no engine membership — the UI
    ///   disables the move there), or whatever the engine throws.
    func moveToTop(id: TorrentID) async throws {
        guard let torrent = await engine.torrent(id: id) else {
            throw TorrentListError.unknownTorrent(id)
        }
        try await torrent.moveQueuePosition(.top)
    }

    /// Re-adds a persisted record to the engine (the shared add + blob-less
    /// retry of `restoreLibrary` and `start(id:)`'s stopped path). Returns
    /// the engine-owned id, or nil when BOTH attempts failed. The record's
    /// source and the store's resume blob are the inputs; `paused` is the
    /// caller's intent (restore passes the record's flag, the start path
    /// passes false).
    private func reAddRecordToEngine(
        _ record: TorrentLibraryRecord, paused: Bool
    ) async -> TorrentID? {
        let blob = libraryStore?.readResumeBlob(id: record.id)
        let options = TorrentAddOptions(
            savePath: record.savePath, paused: paused, resumeData: blob)
        var addedID: TorrentID?
        switch record.source {
        case .torrentFile(let data):
            addedID = try? await engine.addTorrent(data: data, options: options)
            if addedID == nil {
                // Retry without the blob: the metadata itself is the
                // reliable identity source.
                var plain = options
                plain.resumeData = nil
                addedID = try? await engine.addTorrent(data: data, options: plain)
            }
        case .magnet(let link):
            addedID = try? await engine.addMagnet(link: link, options: options)
            if addedID == nil {
                var plain = options
                plain.resumeData = nil
                addedID = try? await engine.addMagnet(link: link, options: plain)
            }
        }
        return addedID
    }

    // MARK: Library persistence

    /// Applies a mutation to the persisted record for `id`. These hooks
    /// only ever UPDATE: a record that is not there is NOT created, so a
    /// missing record stays missing rather than being resurrected with
    /// half-true fields.
    private func updateLibraryRecord(
        id: TorrentID, _ mutate: (inout TorrentLibraryRecord) -> Void
    ) {
        guard let store = libraryStore else { return }
        var records = store.load()
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        mutate(&records[index])
        store.save(records)
    }

    /// Re-adds the persisted library at launch. Called by the composition
    /// root (AppSessionHolder.bootstrap) after the view model is attached,
    /// and ONLY on the GUI path — a hosted test run must never re-add the
    /// user's REAL library.
    ///
    /// Per record:
    ///  - the add source is re-submitted (`.torrent` bytes or the magnet
    ///    link) with the record's savePath, the persisted `paused` flag,
    ///    and the engine's auto-persisted resume blob (when one exists);
    ///  - a re-add that FAILS is retried once WITHOUT the blob (a stale or
    ///    corrupt blob must not cost the user the torrent); a record that
    ///    fails both ways is skipped this launch and KEPT (a silently
    ///    dropped record would lose the torrent permanently);
    ///  - after a successful add: `autoManaged == false` is re-applied via
    ///    setAutoManage(false); `paused == false` is ENFORCED via resume()
    ///    — the bridge ORs the blob's paused flag on re-add and never
    ///    clears it, so a blob claiming "paused" would otherwise override
    ///    a record that says "running".
    ///
    /// STOPPED records are the deliberate exception: NOT re-added to the
    /// engine at all — a restart must not quietly re-queue a stopped
    /// torrent. The row is restored directly in the `.stopped` state (name
    /// from the record; progress degrades to the 0.0 honest default — the
    /// record does not persist progress; the true value lives in the
    /// resume blob). Stopped rows count as restored too.
    ///
    /// - Returns: the number of records restored (re-added to the engine,
    ///   or restored as stopped rows).
    @discardableResult
    func restoreLibrary() async -> Int {
        guard let store = libraryStore else { return 0 }
        var restored = 0
        for record in store.load() {
            if record.stopped {
                // Stopped: restored WITHOUT an engine add. State is set
                // on the appended row directly — appendRow is
                // synchronous, so no await slips between append and the
                // state write.
                appendRow(id: record.id, savePath: record.savePath)
                if let index = rows.firstIndex(where: { $0.id == record.id }) {
                    rows[index].state = .stopped
                    rows[index].name = record.name
                }
                // appendRow armed the gate for the fresh nil-state row;
                // re-evaluate now — an all-stopped restore must leave the
                // timer OFF.
                updatePollGate()
                restored += 1
                continue
            }
            guard let id = await reAddRecordToEngine(record, paused: record.paused)
            else {
                TorrentLibraryStore.log(
                    "record \(record.id) could not be restored (both with and "
                    + "without resume data) — kept in the library, skipped this launch")
                continue
            }
            appendRow(id: id, savePath: record.savePath)
            // Best-effort re-apply: a failure leaves the engine's own
            // restore semantics in place rather than dropping the row.
            if let torrent = await engine.torrent(id: id) {
                if !record.autoManaged {
                    try? await torrent.setAutoManage(false)
                }
                if !record.paused {
                    try? await torrent.resume()
                }
            }
            restored += 1
        }
        return restored
    }

    /// The quit-path snapshot: refreshes every record's state from the
    /// live session, writes the library, THEN requests fresh resume blobs
    /// under a bound (the order is load-bearing — see step 2 below).
    /// Called by the composition root's termination hook
    /// (AppSessionHolder.persistForTermination) — never throws.
    ///
    /// Per torrent:
    ///  - `status()` supplies name / savePath / paused / autoManaged; a
    ///    torrent whose status throws keeps its previous fields — the
    ///    record is never dropped for a status hiccup;
    ///  - STOPPED records fall out of the refresh the same way: no engine
    ///    presence, so the lookup misses and the record stays EXACTLY as
    ///    Stop wrote it — the quit path never un-stops or re-queues a
    ///    stopped record (the blob-save loop skips it too; its blob is
    ///    already on disk);
    ///  - `saveResumeData()` is requested for EVERY torrent CONCURRENTLY
    ///    under a bounded budget (default 5 s): a non-responsive
    ///    libtorrent must not stall the quit. A failed/abandoned save
    ///    leaves the PREVIOUS blob in place (the engine writes the blob
    ///    only when the alert lands), so the worst case is a stale-but-
    ///    valid resume, never a corrupt one;
    ///  - the library is written ONCE — after the state refresh and
    ///    BEFORE the blob saves: membership/state must survive even if a
    ///    blob save hangs to the budget and the quit proceeds without it.
    ///
    /// - Returns: the records as persisted.
    @discardableResult
    func persistTorrentStates(
        resumeSaveBudget: TimeInterval = 5
    ) async -> [TorrentLibraryRecord] {
        guard let store = libraryStore else { return [] }
        // 1. Refresh every record's state fields from live status.
        var records = store.load()
        for index in records.indices {
            guard let torrent = await engine.torrent(id: records[index].id),
                  let status = try? await torrent.status() else { continue }
            records[index].name = status.name
            records[index].savePath = status.savePath
            records[index].paused = !status.state.isActive
            records[index].autoManaged = status.autoManaged
        }
        // 2. Write BEFORE the blob saves: membership/state must survive
        //    even if a blob save hangs to the budget.
        store.save(records)
        // 3. Request fresh resume blobs concurrently under the bound. Each
        //    child polls its own completion flag against a shared deadline:
        //    the engine call may outlive the budget (the engine's own
        //    registry timeout fails its continuation), but the QUIT does
        //    not wait for it.
        await withTaskGroup(of: Void.self) { group in
            let deadline = Date().addingTimeInterval(resumeSaveBudget)
            for record in records {
                guard let torrent = await engine.torrent(id: record.id) else { continue }
                group.addTask {
                    let done = CompletionFlag()
                    Task {
                        _ = try? await torrent.saveResumeData()
                        done.value = true
                    }
                    while !done.value && Date() < deadline {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                }
            }
        }
        return records
    }

    // MARK: Polling

    /// The ~1 s refresh timer, or `nil` when not polling. Main-actor only.
    private var pollTimer: Timer?

    /// Whether the refresh timer is currently scheduled. Internal (not
    /// private) so gate unit tests can observe the gate's DECISION, not
    /// timer timing.
    var isPolling: Bool { pollTimer != nil }

    /// The poll gate's predicate. Reads the rows' OWN state facts — zero
    /// engine cost:
    ///  - EMPTY library -> OFF; the first add re-arms.
    ///  - Every row DEFINITIVELY idle (`.paused` — paused AND not
    ///    auto-managed, which libtorrent's queue manager never starts — or
    ///    `.stopped`, which has NO engine presence at all) -> OFF. This is
    ///    the idle win.
    ///  - ANY other row -> ON:
    ///    - active/transitional states (`.downloading`/`.seeding`/...):
    ///      seeding INCLUDED — its rates change.
    ///    - `.queued`: libtorrent may promote it with no user action (a
    ///      finishing download frees a slot). A gate that ignored queued
    ///      rows could never observe its own promotion — OFF here would
    ///      starve the UI.
    ///    - `nil` state: UNKNOWN — unknown is never idle; ON until
    ///      observed.
    /// 🔴 Reads `rows` (the FULL library), never `visibleRows` — a filter
    /// hiding every active torrent must not stop the poll.
    var pollNeedsToRun: Bool {
        !rows.isEmpty
            && rows.contains { $0.state != .paused && $0.state != .stopped }
    }

    /// Starts the GUI refresh machinery: ARMS the ~1 s refresh timer IF
    /// `pollNeedsToRun` holds. Idempotent — calling it while the gate is ON
    /// keeps the existing timer (no restart churn).
    ///
    /// 🔴 CONVERGENCE AUDIT (every path that changes state OUTSIDE the
    /// poll, and how the UI still converges):
    ///  1. add/addMagnet/restoreLibrary: `appendRow` re-evaluates the gate
    ///     — the fresh row's nil state is "unknown = ON", so the timer
    ///     arms; the engine's add alert also wakes a refresh sooner.
    ///  2. remove: the row is dropped; the gate re-evaluates (an
    ///     all-held remainder switches the poll OFF — correct: the removed
    ///     torrent is gone from every observer).
    ///  3. start/stop/pause (single + bulk): every one routes through a
    ///     LibTorrent mutation that re-arms the engine's gated alert loop,
    ///     whose drained alerts deliver EngineEvents to the attach()
    ///     handler, whose wake-up refresh lands the new state, whose gate
    ///     re-evaluation arms the timer when the row turns active/queued.
    ///  4. Engine-internal transitions (download completion, queue
    ///     promotion with NO user action): the finishing/promoting torrent
    ///     was active or queued, so the alert chain (state_changed_alert →
    ///     drain → event → wake-up refresh → rows update) lands the new
    ///     state and re-evaluates this gate. The promotion chain: the
    ///     finishing download is active (poll running) when it completes;
    ///     libtorrent promotes the queued torrent; the promotion alert
    ///     wakes a refresh; the promoted downloader is active, so the gate
    ///     stays ON. No link depends on a timer that could have been off.
    ///  5. Library restore at launch: appendRow per record -> gate ON
    ///     (nil states) -> the first tick populates.
    func startPolling() {
        updatePollGate()
    }

    /// Stops the refresh timer, if running. Safe to call when not polling.
    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// Arms the ~1 s timer when `pollNeedsToRun` holds and no timer
    /// exists; disarms when it does not. Called from every point that can
    /// flip the predicate. The timer's closure re-enters
    /// `refreshStatuses`, whose gate call may invalidate the firing timer
    /// (all-held library observed): self-invalidation inside a Timer
    /// closure is legal and is exactly the intended OFF transition.
    private func updatePollGate() {
        if pollNeedsToRun {
            guard pollTimer == nil else { return }
            pollTimer = Timer.scheduledTimer(
                withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                // Hop the async refresh back onto the main actor.
                Task { await self?.refreshStatuses() }
            }
        } else {
            stopPolling()
        }
    }

    // MARK: Refresh

    /// Re-reads the session's torrents and each row's status, updating the
    /// raw facts. Rows whose torrent has vanished from the session are
    /// dropped. A removal racing this pass is normal, not an error: the
    /// membership check drops vanished rows, and a status throw leaves the
    /// row unchanged for a later pass.
    ///
    /// 🔴 RACE INVARIANT: this pass must NEVER drop — or fail to update — a
    /// row that a concurrent add appended WHILE the pass was suspended at
    /// an engine await (mid-pass adds used to be squashed and lost
    /// PERMANENTLY, because later passes only iterate `rows`). The
    /// invariant is structural, in three parts:
    ///  1. Membership drops apply ONLY to rows that existed at PASS START
    ///     (`startingRows`, captured BEFORE the `torrents()` await). A
    ///     snapshot's silence is NOT evidence of absence for a row added
    ///     after the snapshot was taken — the next pass judges it.
    ///  2. Status updates land only on rows still PRESENT — a torrent
    ///     removed mid-pass is never resurrected by the pass's stale
    ///     snapshot.
    ///  3. The merge — reading `rows` to writing it — is fully
    ///     SYNCHRONOUS: every engine await happens in phase 1, before the
    ///     merge, so no add or remove can interleave with it.
    ///
    /// 🔴 STOPPED guards: a `.stopped` row is ABSENT from the engine BY
    /// DEFINITION, so the generic membership rule ("not in the snapshot ->
    /// drop") would delete every stopped row, and a stale phase-1 status
    /// would overwrite `.stopped` with the torrent's last live state. Both
    /// are closed SYNCHRONOUSLY in phase 2 (no await added, no new
    /// `rows =` write site — the invariant's three parts untouched):
    ///  (a) the status-update loop skips a merged row whose CURRENT state
    ///      is `.stopped` (stopped during phase 1 — its phase-1 status is
    ///      stale by definition);
    ///  (b) the drop loop skips a pass-start row that was ALREADY
    ///      `.stopped` (engine absence is its defining state);
    ///  (c) the drop loop also skips a pass-start row that BECAME
    ///      `.stopped` during phase 1 (the pass-start capture shows the
    ///      pre-stop state; the merged row shows the truth).
    func refreshStatuses() async {
        // Phase 0: the pass-start membership frame, captured BEFORE the
        // snapshot await (invariant 1).
        let startingRows = rows
        let sessionTorrents = await engine.torrents()
        // Phase 1 (async — every engine await lives HERE): fetch each
        // pass-start row's status. A row missing from the snapshot is
        // recorded for the phase-2 drop, not skipped silently.
        var refreshed: [(id: TorrentID, row: TorrentRow)] = []
        refreshed.reserveCapacity(startingRows.count)
        for row in startingRows {
            guard sessionTorrents.keys.contains(row.id) else {
                // Not in the snapshot: a membership-drop CANDIDATE — but
                // only for a pass-start row (invariant 1).
                continue
            }
            guard let torrent = sessionTorrents[row.id],
                  let status = try? await torrent.status() else {
                // status() threw (removal racing this pass, or a transient
                // query failure). Keep the row as-is; membership decides.
                continue
            }
            refreshed.append((row.id, TorrentRow(
                id: row.id, name: status.name,
                progress: status.progress, state: status.state,
                // The rate/peer facts ride the same refresh pass — a rate
                // change shows on the next tick.
                downloadRate: status.downloadRate,
                uploadRate: status.uploadRate,
                peerCount: status.peerCount,
                seedCount: status.seedCount,
                // The engine's savePath is the source of truth: the
                // append-time seed is corrected here if the engine ever
                // reports a different directory (nothing in the app moves
                // torrents, so this is a stable re-read in practice).
                savePath: status.savePath)))
        }
        // Phase 2 (FULLY SYNCHRONOUS — invariant 3): start from the
        // CURRENT rows (including anything appended or removed while phase
        // 1 was suspended), apply the status updates in place, then the
        // membership drops for pass-start rows the snapshot does not know.
        // No await between the read of `rows` and this assignment.
        var merged = rows
        for entry in refreshed {
            if let index = merged.firstIndex(where: { $0.id == entry.id }) {
                // Stopped guard (a): if the row is `.stopped` NOW (the
                // user stopped mid-pass), the phase-1 status predates the
                // stop and must not overwrite it.
                if merged[index].state != .stopped {
                    merged[index] = entry.row
                }
            }
            // Not present: removed mid-pass — deliberately NOT re-inserted.
        }
        for row in startingRows where !sessionTorrents.keys.contains(row.id) {
            // Stopped guard (b): the row was ALREADY stopped at pass start
            // — engine absence is its defining state, never a drop reason.
            if row.state == .stopped { continue }
            // Stopped guard (c): the row BECAME stopped during phase 1 —
            // the pass-start capture is pre-stop; the merged row is truth.
            if let index = merged.firstIndex(where: { $0.id == row.id }),
               merged[index].state == .stopped { continue }
            merged.removeAll { $0.id == row.id }
        }
        // Equality gate: the assignment — and with it the @Published
        // objectWillChange emission — happens ONLY when the merge actually
        // changed something, so an unchanged pass does not churn the UI.
        // The engine remains the source of truth either way (the phase-1
        // reads still happened).
        // 🔴 The gate lives INSIDE the synchronous phase 2: no await added,
        // no new `rows =` write site, the race invariant's three parts
        // untouched.
        if merged != rows {
            rows = merged
        }
        // Prune the selection to surviving rows: a torrent that vanished
        // must not stay selected. Equality-gated the same way —
        // @Published fires willSet on EVERY set, equal or not.
        if !selection.isEmpty {
            let alive = Set(merged.map(\.id))
            let pruned = selection.intersection(alive)
            if pruned != selection {
                selection = pruned
            }
        }
        // Re-evaluate the poll gate AFTER the merge — these rows are the
        // freshest facts the predicate can read (the last active torrent
        // going idle switches the timer OFF here). See startPolling's
        // convergence audit.
        updatePollGate()
    }
}

/// A lock-guarded one-shot flag — the bounded-wait primitive
/// `persistTorrentStates` uses. Defined here (rather than reusing the
/// test harness's SyncFlag) because the quit path must not drag in the
/// harness's machinery.
final class CompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
