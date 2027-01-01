// LittleTorrent — app layer: torrent list view model. Must never name a
// bridge type; depends ONLY on the TorrentEngine protocol, never the
// concrete engine.
//
// Design facts:
//  - Rows carry RAW FACTS only; presentation lives in RowPresentation.swift.
//  - Add failures throw and create NO row; remove failures propagate and
//    KEEP the row. `rows` changes only after the engine accepts the add or
//    confirms the removal.
//  - Engine events are WAKE-UPS only: the handler triggers a refresh pass;
//    the actions + refresh passes are the source of truth. That keeps the
//    model immune to the missing `torrentRemoved` event.
//  - `Torrent.status()` THROWS on a removed torrent. A removal racing a
//    refresh tick is normal, not an error to surface: the membership check
//    drops vanished rows, and a status throw leaves the row unchanged for
//    a later pass.
//  - The save path is resolved AT ADD TIME via the injected
//    `savePathProvider`; an explicit per-add `savePath:` overrides it.
//    "Ask each time" is honored ONLY in the GUI interactive path — a
//    synchronous AppleEvent handler must never present a modal panel.
//  - Filtering/sorting derive `visibleRows` ONLY — `rows` is never mutated
//    by them (AE list/count read `rows` unfiltered). A nil row state
//    matches only `.all` — a just-added row vanishing from non-All filters
//    until the first refresh is documented behavior, not a bug.
//  - Bulk `start/stop/pause/forceStart/moveToTop/remove(ids:)` are
//    fail-fast loops over the single-id methods (an empty list is a
//    successful no-op; on failure the ids before it are already applied
//    and the ones after it are NOT processed).
//
// PAUSE/STOP SEMANTICS — both have a load-bearing internal order; do not
// "simplify":
//  - `pause(id:)` = `setAutoManage(false)` THEN `pause()`. A bare
//    `pause()` leaves `auto_managed` set, so the state still reads
//    `.queued` and libtorrent's queue manager is entitled to un-pause it;
//    only auto-managed torrents ever enter the manager's lists, so
//    clearing auto-manage first makes the pause stick.
//  - `stop(id:)` = app-level Stopped (libtorrent has no stopped state):
//    `saveResumeData()` — the engine persists the blob BEFORE the call
//    returns — THEN `removeTorrent(id:, deleteFiles: false)`. FILES ARE
//    NEVER DELETED by Stop. A failed blob save throws and NOTHING is
//    removed; a failed removal after a successful save also throws, with
//    the blob on disk and the torrent still in the engine — retry-safe.
//    Stop on an already-stopped row is an idempotent no-op, and so is a
//    stop that arrives while another stop for the same id is in flight.
//  - `start(id:)` on a Stopped row re-adds from the record, then enforces
//    `resume()` — the bridge ORs a blob's paused flag on re-add and never
//    clears it.
//  - `forceStart(id:)` = `setAutoManage(false)` THEN `resume()`: libtorrent
//    2.x has no `force_start` handle method, so force start is a
//    composition of the protocol's own queueing members. The
//    auto-manage-first order mirrors pause's — resuming before clearing
//    auto-manage would let the next recalculation silently undo the force.
//    Force start PERSISTS across restarts; Stop preserves the marker, and
//    an explicit Start on the stopped row CONSUMES it and restores normal
//    queue management. A user-paused torrent never carries the marker.
//  - `remove(id:)` on a Stopped row skips the engine call (no engine
//    membership to remove) and drops the record + blob; the deleteFiles
//    case is a documented limitation (see the method).

import Combine
import Foundation

// MARK: - Errors

/// The view model never names an engine-implementation error type — its
/// own failures are typed here.
enum TorrentListError: Error {
    case unknownTorrent(TorrentID)
    /// `start(id:)` on a STOPPED row could not re-add it: both the
    /// blob-carrying and the blob-less attempts failed. Distinct from
    /// `unknownTorrent` — the row and its record EXIST; the engine refused
    /// the add.
    case reAddFailed(TorrentID)
}

// MARK: - Row

/// One row: raw engine facts, nothing derived. The rate/peer fields
/// default to 0, which means "not observed yet" OR "the engine reports
/// zero" — the row model does not distinguish the two.
struct TorrentRow: Identifiable, Equatable {
    /// Lowercase-hex info-hash string.
    var id: TorrentID
    /// Empty while metadata has not been fetched.
    var name: String
    /// Fraction of wanted data present, 0.0 ... 1.0.
    var progress: Double
    /// `nil` until a refresh pass has observed one (a fresh row has no
    /// status facts yet).
    var state: TorrentState?
    var downloadRate: Int = 0
    var uploadRate: Int = 0
    var peerCount: Int = 0
    /// A SUBSET of `peerCount`.
    var seedCount: Int = 0
    /// Seeded at append time, then kept fresh by the refresh pass — the
    /// engine's `savePath` is the source of truth. `nil` means "not known"
    /// (test-constructed rows).
    var savePath: URL? = nil
}

// MARK: - View model

@MainActor
final class TorrentListViewModel: ObservableObject {
    /// In add order.
    @Published private(set) var rows: [TorrentRow] = []

    /// PRUNED to surviving rows whenever a row leaves the model, so a
    /// bulk action can never address a stale id.
    @Published private(set) var selection: Set<TorrentID> = []

    /// No pruning here — the platform list only ever selects visible
    /// rows; the model prunes on its own removal/vanish paths.
    func setSelection(_ ids: Set<TorrentID>) {
        selection = ids
    }

    private let engine: any TorrentEngine
    /// Evaluated at ADD TIME, never cached at init.
    private let savePathProvider: @MainActor () -> URL

    // MARK: Filter/sort state

    @Published private(set) var nameFilter: String
    @Published private(set) var statusFilter: TorrentStatusFilter
    @Published private(set) var rowSort: RowSort

    /// The VM's converged copy of the persisted preferences. The STORE —
    /// not this copy — is the source of truth: the VM owns only the three
    /// filter/sort fields, and writes go through `writeThrough`
    /// (merge-on-write) so a `saveLocation` changed in the window is
    /// never clobbered.
    private var persistedPreferences: AppPreferences

    /// Optional — nil in pure tests.
    private let preferencesStore: PreferencesStore?

    /// Optional — nil disables library persistence; every hook is a no-op
    /// on nil.
    private let libraryStore: TorrentLibraryStore?

    /// Ids whose `stop(id:)` is IN FLIGHT (suspended inside the save/
    /// removal awaits). Main-actor only — a plain set needs no lock. See
    /// the dedup guard in `stop(id:)`.
    private var stopsInFlight: Set<TorrentID> = []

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

    convenience init(engine: any TorrentEngine, savePath: URL) {
        self.init(engine: engine, savePathProvider: { savePath })
    }

    /// Must be called once after the engine is running, before adding
    /// torrents. Events are wake-ups only — the handler ignores the
    /// payload and triggers a refresh pass.
    func attach() async {
        await engine.setEventHandler { [weak self] _ in
            // A burst of events causes a burst of refresh passes —
            // idempotent by construction.
            Task { await self?.refreshStatuses() }
        }
    }

    // MARK: Adding

    /// Throws if the add fails — no row is created in that case.
    @discardableResult
    func add(torrentData: Data, savePath: URL? = nil) async throws -> TorrentID {
        let options = TorrentAddOptions(savePath: savePath ?? savePathProvider())
        let id = try await engine.addTorrent(data: torrentData, options: options)
        appendRow(id: id, savePath: options.savePath)
        // Written only after the engine accepted the add; add-time state
        // is the fresh-add defaults (not paused, auto-managed).
        libraryStore?.upsert(TorrentLibraryRecord(
            id: id, source: .torrentFile(torrentData),
            savePath: options.savePath, name: "",
            paused: false, autoManaged: true))
        return id
    }

    /// The row exists immediately with an empty name — metadata may never
    /// arrive without peers.
    @discardableResult
    func addMagnet(link: String, savePath: URL? = nil) async throws -> TorrentID {
        let options = TorrentAddOptions(savePath: savePath ?? savePathProvider())
        let id = try await engine.addMagnet(link: link, options: options)
        appendRow(id: id, savePath: options.savePath)
        libraryStore?.upsert(TorrentLibraryRecord(
            id: id, source: .magnet(link),
            savePath: options.savePath, name: "",
            paused: false, autoManaged: true))
        return id
    }

    private func appendRow(id: TorrentID, savePath: URL) {
        guard !rows.contains(where: { $0.id == id }) else { return }
        rows.append(TorrentRow(id: id, name: "", progress: 0.0, state: nil,
                               savePath: savePath))
        // The fresh row's nil state is "unknown = ON", so adding into an
        // idle (or empty) library arms the timer here.
        updatePollGate()
    }

    // MARK: Removing

    /// DOCUMENTED LIMITATION: `deleteFiles: true` on a Stopped row CANNOT
    /// delete the files — enumerating them needs libtorrent's metadata,
    /// which Stop released. The files stay on disk (reported on stderr);
    /// the recovery is Start (re-add) → Remove & Delete Files.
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
        selection.remove(id)
        // An all-held (paused/stopped) remainder switches the timer OFF.
        updatePollGate()
        // Record and blob go together: a removed torrent must not come
        // back on the next launch.
        libraryStore?.remove(id: id)
    }

    // MARK: Bulk actions

    // All bulk forms are fail-fast loops over the single-id methods: the
    // first failure propagates; ids before it are already applied and the
    // ones after it are NOT processed. An empty list is a no-op.
    func start(ids: [TorrentID]) async throws {
        for id in ids { try await start(id: id) }
    }

    func stop(ids: [TorrentID]) async throws {
        for id in ids { try await stop(id: id) }
    }

    func pause(ids: [TorrentID]) async throws {
        for id in ids { try await pause(id: id) }
    }

    func forceStart(ids: [TorrentID]) async throws {
        for id in ids { try await forceStart(id: id) }
    }

    func moveToTop(ids: [TorrentID]) async throws {
        for id in ids { try await moveToTop(id: id) }
    }

    /// A mid-list failure leaves the already-removed rows gone and the
    /// rest present.
    func remove(ids: [TorrentID], deleteFiles: Bool) async throws {
        for id in ids { try await remove(id: id, deleteFiles: deleteFiles) }
    }

    // MARK: Filter/sort setters

    /// Publishes AND writes through to the injected PreferencesStore
    /// (merge-on-write — see `writeThrough`; a nil store is a no-op
    /// persist).
    func setNameFilter(_ value: String) {
        nameFilter = value
        writeThrough { $0.nameFilter = value }
    }

    func setStatusFilter(_ value: TorrentStatusFilter) {
        statusFilter = value
        writeThrough { $0.statusFilter = value }
    }

    func setRowSort(_ value: RowSort) {
        rowSort = value
        writeThrough { $0.rowSort = value }
    }

    /// Merge-on-write: load the store's CURRENT state, apply only the
    /// owned field, save the merged result. Both holders are @MainActor,
    /// so the sequence is atomic.
    private func writeThrough(_ apply: (inout AppPreferences) -> Void) {
        guard let store = preferencesStore else {
            // Nil store (pure tests): publish-only.
            apply(&persistedPreferences)
            return
        }
        var current = store.load()
        apply(&current)
        store.save(current)
        persistedPreferences = current
    }

    // MARK: Derived visible rows

    /// `rows` itself is NEVER mutated here: AE `list`/`count` read `rows`
    /// unfiltered, so display filters can't change what those report.
    var visibleRows: [TorrentRow] {
        let filtered = rows.filter { row in
            RowFilter.matchesName(row, query: nameFilter)
                && RowFilter.matchesStatus(row, filter: statusFilter)
        }
        return RowSorting.sorted(filtered, by: rowSort)
    }

    // MARK: Global library totals + empty-state classification

    /// GLOBAL STATE: the status bar and dock badge must show the GLOBAL
    /// library state, irrespective of filters — this seam reads `rows`,
    /// NEVER `visibleRows`. Both consumers ride this one seam; no
    /// parallel totals math.
    var globalTotals: LibraryTotals {
        LibraryAggregates.totals(for: rows)
    }

    /// nil when the visible list has content; the view holds no
    /// classification logic.
    var emptyListState: EmptyListState? {
        EmptyListState.classify(
            rowsCount: rows.count, visibleCount: visibleRows.count)
    }

    // MARK: Start / stop / pause

    /// Starts a torrent. Two paths:
    ///  - in the engine: `resume()`;
    ///  - STOPPED (no engine membership): RE-ADD from the library record
    ///    (source + saved resume blob, `paused: false`), then `resume()` —
    ///    the bridge ORs a blob's paused flag on re-add and never clears
    ///    it, so enforcement is needed. The blob-less retry guards against
    ///    a stale or corrupt blob. The row's state returns to `nil`
    ///    (unknown = poll ON) so the next refresh repopulates it.
    ///
    ///    The durable `forceStarted` marker decides auto-manage here: if
    ///    set, the re-add restores the normal queue-managed state
    ///    (`setAutoManage(true)` + `resume()`, marker CONSUMED). If not,
    ///    the re-add is `resume()` ONLY: a user-paused torrent carries the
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
        // Live again: state unknown (nil = poll ON), name/progress keep
        // their last-observed facts, rates/peers stay at zero.
        if let index = rows.firstIndex(where: { $0.id == id }) {
            rows[index].state = nil
            rows[index].downloadRate = 0
            rows[index].uploadRate = 0
            rows[index].peerCount = 0
            rows[index].seedCount = 0
        }
        updatePollGate()
        // The record leaves the stopped state and CONSUMES the
        // forceStarted marker (restore is an explicit Start, never a
        // restart). `autoManaged` flips only when enforcement restored it
        // — the record must say what the engine now is.
        updateLibraryRecord(id: id) {
            $0.stopped = false
            $0.paused = false
            if record.forceStarted { $0.autoManaged = true }
            $0.forceStarted = false
        }
    }

    /// Stops a torrent: app-level STOPPED. Sequence (each order
    /// load-bearing — see the file header):
    ///  1. `saveResumeData()` — progress survives the removal that
    ///     follows. A FAILED save throws and NOTHING is removed: removing
    ///     without the save would silently lose every piece downloaded
    ///     since the last blob.
    ///  2. `removeTorrent(id:, deleteFiles: false)` — FILES stay on disk.
    ///     A failed removal also throws, with the blob persisted and the
    ///     torrent still in the engine: retry-safe.
    ///  3. The row shows `.stopped` with zero rates/peers; the record is
    ///     mirrored `stopped=true, paused=true` (`autoManaged` is
    ///     meaningless without engine presence — kept as-is).
    ///
    /// Stop on an already-stopped row is an idempotent NO-OP, and so is a
    /// Stop that arrives WHILE another stop for the same id is in flight
    /// (see `stopsInFlight`) — a concurrent duplicate save is refused by
    /// the engine's request registry, so the view model never issues one.
    ///
    /// - Throws: `TorrentListError.unknownTorrent` if the session does not
    ///   know the id (and the row is not stopped), or whatever the engine
    ///   throws from the save/remove.
    func stop(id: TorrentID) async throws {
        // Idempotent no-op on an already-stopped row.
        if let row = rows.first(where: { $0.id == id }), row.state == .stopped {
            return
        }
        // In-flight dedup: a second Stop fired while the first is still
        // suspended (double-click, toolbar toggle + context menu) must be
        // a no-op, NOT a concurrent second save — the engine's
        // resume-request registry rejects a duplicate in-flight request
        // (resumeDataAlreadyPending), which surfaced to the user as an
        // error dialog and left THE REFUSED stop unapplied. The in-flight
        // stop completes the job; the duplicate returns. Main-actor only:
        // the set and the awaits' resumption are serialized by the actor.
        guard !stopsInFlight.contains(id) else { return }
        stopsInFlight.insert(id)
        defer { stopsInFlight.remove(id) }
        guard let torrent = await engine.torrent(id: id) else {
            throw TorrentListError.unknownTorrent(id)
        }
        // Capture the row's facts BEFORE the awaits: a refresh pass can
        // observe the post-removal absence while this function is still
        // suspended (the row is not yet `.stopped`, so the phase-2 stopped
        // guards do not cover it) and drop it. Step 3 re-appends from
        // this capture if that happened (self-healing).
        let priorRow = rows.first(where: { $0.id == id })
        // Blob save FIRST — the returned blob is deliberately unused;
        // the disk write is the point.
        _ = try await torrent.saveResumeData()
        try await engine.removeTorrent(id: id, deleteFiles: false)
        // Synchronous: no await between the removal's success and these
        // writes, so the main actor keeps them atomic.
        if let index = rows.firstIndex(where: { $0.id == id }) {
            rows[index].state = .stopped
            rows[index].downloadRate = 0
            rows[index].uploadRate = 0
            rows[index].peerCount = 0
            rows[index].seedCount = 0
        } else if let prior = priorRow {
            // Dropped mid-pass by a refresh that saw the removal but not
            // yet this write: re-append from the capture. The savePath
            // fallback keeps appendRow's "no row without a save path"
            // contract for the path-less nil case.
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
    /// order. A bare `pause()` leaves `auto_managed` set, so the queue
    /// manager is entitled to un-pause the torrent and the state still
    /// reads `.queued`. Clearing auto-manage first takes it out of the
    /// queue manager's lists, so the pause sticks. Do NOT "simplify" this.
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
        // A deliberate PAUSE supersedes any earlier force start — the
        // marker clears so a later Stop->Start does NOT restore queue
        // management over the user's hold.
        updateLibraryRecord(id: id) {
            $0.paused = true
            $0.autoManaged = false
            $0.forceStarted = false
        }
    }

    /// Force-starts a torrent: runs it NOW even at or over the session's
    /// queue limit — `setAutoManage(false)` THEN `resume()`, in that order.
    ///
    /// libtorrent 2.x has NO `force_start` handle method, so force start
    /// is a composition of the `Torrent` protocol's own queueing members:
    ///  - `setAutoManage(false)` takes the torrent out of the queue
    ///    manager's lists, and the call fires the manager's recalculation
    ///    — with the torrent already out, the recalculation cannot
    ///    re-pause it;
    ///  - `resume()` clears the graceful pause and starts it, over the
    ///    limit if need be.
    ///
    /// The ORDER matters: resuming before clearing auto-manage would leave
    /// an over-limit torrent active AND auto-managed for a window — the
    /// next recalculation could gracefully pause it, silently undoing the
    /// force.
    ///
    /// Enablement lives in the UI (`forceStartEnabled` — `.queued` only);
    /// this method itself is state-agnostic.
    ///
    /// Persistence: the record mirror below is what `restoreLibrary`
    /// re-applies at launch, so a plain RESTART keeps the torrent
    /// force-started — the marker is NOT consumed by the restart path. An
    /// explicit Start on the stopped row CONSUMES the marker and restores
    /// the normal queue-managed state. A user-paused torrent never
    /// carries the marker (Pause clears it).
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
        // A restart re-applies the pair WITHOUT consuming the marker;
        // Stop->Start reads the marker to restore normal queue management.
        updateLibraryRecord(id: id) {
            $0.paused = false
            $0.autoManaged = false
            $0.forceStarted = true
        }
    }

    /// Moves a torrent to the TOP of the session's download queue:
    /// `moveQueuePosition(.top)` — the engine implements it as
    /// `queue_position_set(0)`: index 0 of the download queue, others
    /// shift back with relative order intact. The queue manager
    /// partial-sorts auto-managed downloaders BY position and hands out
    /// free slots smallest-first, so position 0 is exactly "gets the next
    /// free slot" — works at AND over the queue limit.
    ///
    /// A queued torrent is the only meaningful target (`moveToTopEnabled`
    /// — `.queued` only): the recalculation only considers AUTO-MANAGED
    /// torrents, so the move is observably inert on anything else. This
    /// method itself is state-agnostic.
    ///
    /// NO record mirror — a deliberate LIMITATION: libtorrent does NOT
    /// persist queue positions, and on load torrents are re-queued in ADD
    /// order. Move-to-top is a RUNNING-SESSION operation; storing an
    /// app-side copy would create a second source of truth for a fact the
    /// engine itself does not persist.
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

    /// Re-adds the persisted library at launch. Called only on the GUI
    /// path — a hosted test run must never re-add the user's REAL library.
    ///
    /// Per record: re-submit the source (torrent bytes or magnet link)
    /// with the record's savePath, the persisted `paused` flag, and the
    /// resume blob when one exists. A failed re-add is retried once
    /// WITHOUT the blob (a stale or corrupt blob must not cost the user
    /// the torrent); a record that fails both ways is skipped this launch
    /// and KEPT (a silently dropped record would lose the torrent
    /// permanently). After a successful add: `autoManaged == false` is
    /// re-applied via setAutoManage(false); `paused == false` is
    /// ENFORCED via resume() — the bridge ORs the blob's paused flag on
    /// re-add and never clears it.
    ///
    /// STOPPED records are NOT re-added to the engine at all — a restart
    /// must not quietly re-queue a stopped torrent. The row is restored
    /// directly in the `.stopped` state; progress degrades to 0.0 (the
    /// record does not persist progress; the true value lives in the
    /// resume blob). Stopped rows count as restored too.
    ///
    /// - Returns: the number of records restored.
    @discardableResult
    func restoreLibrary() async -> Int {
        guard let store = libraryStore else { return 0 }
        var restored = 0
        for record in store.load() {
            if record.stopped {
                // appendRow is synchronous, so no await slips between
                // the append and the state write.
                appendRow(id: record.id, savePath: record.savePath)
                if let index = rows.firstIndex(where: { $0.id == record.id }) {
                    rows[index].state = .stopped
                    rows[index].name = record.name
                }
                // Re-evaluate now — an all-stopped restore must leave
                // the timer OFF.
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
            // restore semantics in place.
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
    /// Never throws.
    ///
    ///  - a torrent whose `status()` throws keeps its previous fields —
    ///    the record is never dropped for a status hiccup; STOPPED
    ///    records fall out the same way and stay EXACTLY as Stop wrote
    ///    them — the quit path never un-stops a stopped record;
    ///  - blob saves run CONCURRENTLY under a bounded budget (default
    ///    5 s): a non-responsive libtorrent must not stall the quit. A
    ///    failed/abandoned save leaves the PREVIOUS blob in place, so the
    ///    worst case is a stale-but-valid resume;
    ///  - the library is written ONCE — after the state refresh and
    ///    BEFORE the blob saves: membership/state must survive even if a
    ///    blob save hangs to the budget.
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

    /// Internal (not private) so gate unit tests can observe the gate's
    /// DECISION, not timer timing.
    var isPolling: Bool { pollTimer != nil }

    /// The poll gate's predicate. Reads the rows' OWN state facts — zero
    /// engine cost: OFF only when EMPTY, or when every row is
    /// DEFINITIVELY idle (`.paused` or `.stopped`). ANY other row -> ON:
    /// active/seeding states, `.queued` (libtorrent may promote it with
    /// no user action, and a gate that ignored queued rows could never
    /// observe its own promotion), or `nil` (unknown is never idle).
    /// Reads `rows` (the FULL library), never `visibleRows` — a filter
    /// hiding every active torrent must not stop the poll.
    var pollNeedsToRun: Bool {
        !rows.isEmpty
            && rows.contains { $0.state != .paused && $0.state != .stopped }
    }

    /// ARMS the ~1 s refresh timer IF `pollNeedsToRun` holds. Idempotent.
    ///
    /// CONVERGENCE AUDIT — every path that changes state OUTSIDE the poll
    /// still converges:
    ///  - add/addMagnet/restoreLibrary: `appendRow` re-evaluates the gate
    ///    (fresh nil state = unknown = ON); the add alert also wakes a
    ///    refresh sooner.
    ///  - remove: the gate re-evaluates; an all-held remainder switches
    ///    the poll OFF.
    ///  - start/stop/pause: each routes through a mutation that re-arms
    ///    the engine's alert loop, whose alerts wake a refresh that lands
    ///    the new state and re-evaluates the gate.
    ///  - Engine-internal transitions (completion, queue promotion with
    ///    NO user action): the acting torrent was active or queued, so
    ///    the alert chain lands the new state and re-evaluates this gate.
    ///    No link depends on a timer that could have been off.
    func startPolling() {
        updatePollGate()
    }

    /// Stops the refresh timer, if running. Safe to call when not polling.
    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// Called from every point that can flip the predicate. The timer's
    /// closure re-enters `refreshStatuses`, whose gate call may invalidate
    /// the firing timer — self-invalidation inside a Timer closure is
    /// legal and is the intended OFF transition.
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
    /// RACE INVARIANT: this pass must NEVER drop — or fail to update — a
    /// row that a concurrent add appended WHILE the pass was suspended at
    /// an engine await (mid-pass adds used to be lost PERMANENTLY, because
    /// later passes only iterate `rows`). Structural, in three parts:
    ///  1. Membership drops apply ONLY to rows that existed at PASS START
    ///     (`startingRows`, captured BEFORE the `torrents()` await). A
    ///     snapshot's silence is not evidence of absence for a row added
    ///     after the snapshot.
    ///  2. Status updates land only on rows still PRESENT — a torrent
    ///     removed mid-pass is never resurrected by the stale snapshot.
    ///  3. The merge (read `rows` -> write `rows`) is fully SYNCHRONOUS:
    ///     every engine await happens in phase 1, before the merge.
    ///
    /// STOPPED guards — a `.stopped` row is absent from the engine BY
    /// DEFINITION, so the membership rule would delete it and a stale
    /// phase-1 status would overwrite `.stopped`. Both are closed
    /// synchronously in phase 2 (invariant untouched):
    ///  (a) the status-update loop skips a row whose CURRENT state is
    ///      `.stopped` (its phase-1 status is stale by definition);
    ///  (b) the drop loop skips a pass-start row that was ALREADY
    ///      `.stopped` (absence is its defining state);
    ///  (c) the drop loop also skips a pass-start row that BECAME
    ///      `.stopped` during phase 1 (the merged row shows the truth).
    func refreshStatuses() async {
        // Phase 0: pass-start membership frame, BEFORE the snapshot
        // await (invariant 1).
        let startingRows = rows
        let sessionTorrents = await engine.torrents()
        // Phase 1 (async — every engine await lives HERE): fetch each
        // pass-start row's status.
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
        // CURRENT rows (including anything appended while phase 1 was
        // suspended), apply status updates, then membership drops for
        // pass-start rows the snapshot does not know.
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
        // Equality gate inside synchronous phase 2: assign ONLY when the
        // merge changed something, so an unchanged pass does not churn
        // the UI.
        if merged != rows {
            rows = merged
        }
        // Equality-gated the same way — @Published fires willSet on EVERY
        // set, equal or not.
        if !selection.isEmpty {
            let alive = Set(merged.map(\.id))
            let pruned = selection.intersection(alive)
            if pruned != selection {
                selection = pruned
            }
        }
        // Re-evaluate the poll gate AFTER the merge — these rows are the
        // freshest facts the predicate can read.
        updatePollGate()
    }
}

/// Defined here rather than reusing the test harness's SyncFlag: the
/// quit path must not drag in the harness's machinery.
final class CompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
