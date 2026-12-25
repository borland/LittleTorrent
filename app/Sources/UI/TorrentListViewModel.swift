// LittleTorrent — app layer: torrent list view model (piece 3b).
//
// Boundary discipline (2a-Q1(a)): this lives in app/Sources/UI/ and must
// never name a bridge type — only EngineLibtorrent/ touches the bridge. It
// depends ONLY on the TorrentEngine protocol (constructor-injected), never
// on the concrete engine, and only on the frozen value types in Engine/.
//
// Design (breakdown-3.md §3b):
//  - Rows carry RAW FACTS only (id, name, progress, state). Presentation
//    fields (progressText, name fallback, state labels) are 3c's job.
//  - Add failures throw to the caller and create NO row; a row is appended
//    only after the engine has accepted the add.
//  - Remove failures propagate; the row is dropped only after the engine
//    confirms the removal.
//  - Events are WAKE-UPS only: the registered @MainActor handler triggers a
//    refresh pass, and the actions + refresh pass are the source of truth.
//    This keeps the design testable and immune to the missing
//    `torrentRemoved` event (the UI is the only remover and drops its own
//    row on a successful remove).
//  - `Torrent.status()` THROWS on a removed torrent. A removal racing a
//    refresh tick is a normal occurrence, not an error to surface: the
//    membership check drops vanished rows, and a status throw on a torrent
//    still present in the session snapshot leaves the row unchanged so a
//    later pass can re-read it.
//
// Piece 3c adds the presentation-adjacent behavior that lives on the model:
//  - `start(id)` = engine `resume()`.
//  - `stop(id)` = `setAutoManage(false)` THEN `pause()` — the 2i-established
//    pattern. A bare `pause()` on an auto-managed torrent reads `.queued`
//    (paused && autoManaged) and libtorrent's auto-manager is entitled to
//    un-pause it, so the user's stop intent is not observably honored. The
//    ORDER is load-bearing (2i mutation M6). Do not "simplify" this.
//  - `startPolling()`/`stopPolling()` — a ~1 s main-actor timer calling
//    `refreshStatuses()`. The timer is GUI-only sugar: tests call
//    `refreshStatuses()` directly and assert on bounded polls, never on
//    timer timing.
//  - Row enablement (start/stop availability) is presentation and lives in
//    RowPresentation.swift, derived from `TorrentState.isActive`.
//
// Improvement 2 (multi-selection) adds:
//  - `selection` — the published Set of selected torrent ids, set through
//    `setSelection(_:)` (the view binds it to the List's selection) and
//    PRUNED to surviving rows whenever rows leave the model (a removed
//    torrent, or one vanished from the session at a refresh pass), so the
//    selection never carries a stale id.
//  - `pause(id:)` — the bare engine `pause()`, WITHOUT the stop
//    setAutoManage(false) preamble: a soft, queue-respecting pause
//    (contrast `stop(id:)`, the 2i-established hard stop). The soft/hard
//    distinction is the 2i/3c finding applied deliberately: Stop exists
//    BECAUSE a bare pause leaves the torrent auto-managed (it reads
//    `.queued`) and libtorrent's queue manager is ENTITLED to un-pause
//    it; Pause is the action that accepts that semantics.
//  - Bulk `start(ids:)` / `stop(ids:)` / `pause(ids:)` /
//    `remove(ids:deleteFiles:)` — fail-fast loops over the single-id
//    methods (an empty id list is a successful no-op; on a failure the
//    ids before it have already been applied and the ones after it are
//    NOT processed — the error propagates to the caller).

// Piece 5b adds the save-path provider and the filter/sort pipeline:
//  - Save-path plumbing (resolution 3): the save location is an injected
//    `savePathProvider` closure evaluated INSIDE add/addMagnet at ADD TIME —
//    never cached at init (the `savepath` scenario's check 2 proves
//    liveness against the real engine; 5b mutation M1 targets it). An
//    explicit per-add `savePath:` argument overrides the provider —
//    explicit wins, else provider (5b mutation M2 targets it). The
//    convenience `init(engine:savePath:)` maps to a CONSTANT provider, so
//    every pre-5b call site keeps compiling untouched (F2). "Ask each
//    time" is honored ONLY in the GUI interactive path (5c presents
//    NSOpenPanel and passes the chosen folder as the explicit override);
//    the AE/panel-less add path uses the provider's no-panel default — a
//    synchronous AE handler must never present a modal panel.
//  - Filter/sort (resolution 7): nameFilter/statusFilter/rowSort are seeded
//    from an injected AppPreferences (5a) and publish AND write through an
//    optional injected PreferencesStore (nil in pure tests). Filtering/
//    sorting derive `visibleRows` ONLY — `rows` itself is NEVER mutated by
//    filtering/sorting (AE list/count read `rows` unfiltered; step 4's
//    proven semantics hold). The nil-state rule (F4): a nil state matches
//    ONLY `.all` — a just-added row vanishes from every non-All filter
//    until the first refresh; documented behavior, not a bug.

import Combine
import Foundation

// MARK: - Errors

/// Errors surfaced by view-model actions. The view model never names an
/// engine-implementation error type (boundary discipline) — its own failures
/// are typed here.
enum TorrentListError: Error {
    /// `start`/`stop`/`pause` (single-id and bulk forms) addressed a torrent
    /// the session does not know.
    case unknownTorrent(TorrentID)
}

// MARK: - Row

/// One row of the torrent list: raw engine facts, nothing derived.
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
}

// MARK: - View model

/// State and operations for the torrent list.
///
/// `@MainActor` throughout: the engine's event handler is a `@MainActor`
/// closure (EngineEvent.swift:20) and progress is polled, never evented, so
/// every mutation of `rows` happens on the main actor.
@MainActor
final class TorrentListViewModel: ObservableObject {
    /// The list, in add order. Published so views (3e) can observe it.
    @Published private(set) var rows: [TorrentRow] = []

    /// The selected torrent ids (improvement 2). The view binds it to the
    /// List's selection (cmd-click / shift-click / cmd-A are the platform
    /// list's own behavior). It is PRUNED to surviving rows whenever a row
    /// leaves the model — a successful `remove` or a torrent that vanished
    /// from the session at a refresh pass — so a bulk action can never be
    /// addressed at a stale id.
    @Published private(set) var selection: Set<TorrentID> = []

    /// Replaces the selection. Called by the view's List-selection binding;
    /// no pruning here (the platform list only ever selects visible rows —
    /// the model prunes on its own removal/vanish paths instead).
    func setSelection(_ ids: Set<TorrentID>) {
        selection = ids
    }

    /// The engine — consumed strictly through the protocol.
    private let engine: any TorrentEngine
    /// The save-path provider (piece 5b, resolution 3): evaluated INSIDE
    /// add/addMagnet at ADD TIME — never cached at init. An explicit
    /// per-add `savePath:` argument overrides it (explicit wins, else
    /// provider).
    private let savePathProvider: @MainActor () -> URL

    // MARK: Filter/sort state (piece 5b)

    /// Case-insensitive substring filter on the display name (F3's fallback
    /// included; empty query matches all). Seeded from the injected
    /// AppPreferences; published on change; written through to the injected
    /// PreferencesStore (nil in pure tests).
    @Published private(set) var nameFilter: String
    /// Status bucket filter (5a's `TorrentStatusFilter`; a nil state matches
    /// ONLY `.all` — F4).
    @Published private(set) var statusFilter: TorrentStatusFilter
    /// Row ordering (`.none` = add order — the default).
    @Published private(set) var rowSort: RowSort

    /// The view model's converged view of the persisted preferences
    /// (piece 5d's single-source-of-truth resolution). Seeded from the
    /// injected `AppPreferences` (the bootstrap seeds it FROM the store's
    /// loaded state); on every filter/sort write it is REFRESHED from the
    /// merged store state (see `writeThrough`). The store — not this copy —
    /// is the source of truth: the view model owns ONLY the three
    /// filter/sort fields, and `saveLocation` (owned by the preferences
    /// window via `PreferencesModel.update(saveLocation:)`) is never
    /// written from here. The pre-5d write path saved this whole SEEDED
    /// copy, which clobbered a `saveLocation` the window had changed in
    /// the meantime — the clobber the pinning test
    /// `testWindowAndToolbarChangesNeverClobberEachOther` now proves
    /// impossible.
    private var persistedPreferences: AppPreferences

    /// Optional — nil in pure tests (XCTest builds without a store).
    private let preferencesStore: PreferencesStore?

    init(
        engine: any TorrentEngine,
        savePathProvider: @escaping @MainActor () -> URL,
        preferences: AppPreferences = AppPreferences(),
        preferencesStore: PreferencesStore? = nil
    ) {
        self.engine = engine
        self.savePathProvider = savePathProvider
        self.persistedPreferences = preferences
        self.preferencesStore = preferencesStore
        self.nameFilter = preferences.nameFilter
        self.statusFilter = preferences.statusFilter
        self.rowSort = preferences.rowSort
    }

    /// Convenience init (F2): a CONSTANT save-path provider. Every pre-5b
    /// call site (tests, selftest scenarios, the GUI bootstrap) uses this
    /// form and keeps compiling untouched.
    convenience init(engine: any TorrentEngine, savePath: URL) {
        self.init(engine: engine, savePathProvider: { savePath })
    }

    /// Registers the engine event handler. Must be called once after the
    /// engine is running, before adding torrents.
    ///
    /// The handler does NOTHING with the event payload — events are wake-ups
    /// that trigger a refresh pass, which re-reads the session and each
    /// row's status. (There is deliberately no `torrentRemoved` event; the
    /// wake-up design does not need one.)
    func attach() async {
        await engine.setEventHandler { [weak self] _ in
            // The handler is already on the main actor; the Task hops the
            // async refresh back onto it. A burst of events causes a burst
            // of refresh passes — idempotent by construction.
            Task { await self?.refreshStatuses() }
        }
    }

    // MARK: Adding

    /// Adds a torrent from `.torrent` file contents.
    ///
    /// The save path is resolved AT ADD TIME (piece 5b, resolution 3): the
    /// explicit `savePath:` argument wins; otherwise the injected
    /// `savePathProvider` is evaluated now (never cached at init).
    ///
    /// - Returns: the engine-owned `TorrentID` of the added torrent.
    /// - Throws: if the data is invalid or the add fails — in that case NO
    ///   row is created (the row is appended only after the engine accepts).
    @discardableResult
    func add(torrentData: Data, savePath: URL? = nil) async throws -> TorrentID {
        let id = try await engine.addTorrent(
            data: torrentData,
            options: TorrentAddOptions(savePath: savePath ?? savePathProvider()))
        appendRow(id: id)
        return id
    }

    /// Adds a magnet link. The row exists immediately with an empty name —
    /// `TorrentStatus.name` is `""` until metadata arrives, which may never
    /// happen without peers.
    ///
    /// The save path is resolved AT ADD TIME, exactly as `add` does:
    /// explicit `savePath:` wins, else the provider is evaluated now.
    ///
    /// - Returns: the engine-owned `TorrentID` (the magnet's info-hash).
    /// - Throws: if the link is invalid or the add fails — NO row is created.
    @discardableResult
    func addMagnet(link: String, savePath: URL? = nil) async throws -> TorrentID {
        let id = try await engine.addMagnet(
            link: link,
            options: TorrentAddOptions(savePath: savePath ?? savePathProvider()))
        appendRow(id: id)
        return id
    }

    private func appendRow(id: TorrentID) {
        guard !rows.contains(where: { $0.id == id }) else { return }
        rows.append(TorrentRow(id: id, name: "", progress: 0.0, state: nil))
    }

    // MARK: Removing

    /// Removes a torrent from the session and, on success, drops its row.
    ///
    /// - Throws: if the removal fails — the row is KEPT in that case (the
    ///   error is surfaced to the caller; the list still reflects the
    ///   session).
    func remove(id: TorrentID, deleteFiles: Bool) async throws {
        try await engine.removeTorrent(id: id, deleteFiles: deleteFiles)
        rows.removeAll { $0.id == id }
        // A removed torrent cannot stay selected (improvement 2).
        selection.remove(id)
    }

    // MARK: Bulk actions (improvement 2)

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

    /// Applies `remove(id:deleteFiles:)` to every id, in order — the whole
    /// selection's rows are dropped as each removal succeeds (a mid-list
    /// failure leaves the already-removed rows gone and the rest present,
    /// mirroring the single-remove contract).
    func remove(ids: [TorrentID], deleteFiles: Bool) async throws {
        for id in ids { try await remove(id: id, deleteFiles: deleteFiles) }
    }

    // MARK: Filter/sort setters (piece 5b; write path corrected in piece 5d)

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

    /// Merge-on-write persist for the ONE field the toolbar owns
    /// (piece 5d, single-source-of-truth resolution): the store is the
    /// source of truth, so the write loads the store's CURRENT state,
    /// applies only the owned field, saves the merged result, and
    /// refreshes `persistedPreferences` from it — a `saveLocation`
    /// changed via the preferences window is NEVER clobbered by this
    /// write (the pre-5d code saved the whole SEEDED copy, clobbering it
    /// back; the pinning test
    /// `testWindowAndToolbarChangesNeverClobberEachOther` fails by name
    /// under that mutation). Both holders are @MainActor — no true
    /// concurrency; the load-apply-save sequence is atomic on the main
    /// actor.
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

    // MARK: Derived visible rows (piece 5b, resolution 7)

    /// The rows to DISPLAY: name filter (case-insensitive substring of the
    /// display name — F3's fallback included; empty query matches all) AND
    /// status filter (5a's buckets via `RowFilter.matchesStatus`; a NIL
    /// state matches ONLY `.all` — F4), then a STABLE sort (`RowSorting`;
    /// `.none` = add order). The matching/sort functions are pure
    /// (RowFilterSort.swift) — no engine, no state.
    ///
    /// 🔴 `rows` itself is NEVER mutated by filtering/sorting (resolution
    /// 7): AE `list`/`count` read `rows` unfiltered, so step 4's proven
    /// semantics hold regardless of the display filters. 5b mutation M3
    /// targets this invariant.
    var visibleRows: [TorrentRow] {
        let filtered = rows.filter { row in
            RowFilter.matchesName(row, query: nameFilter)
                && RowFilter.matchesStatus(row, filter: statusFilter)
        }
        return RowSorting.sorted(filtered, by: rowSort)
    }

    // MARK: Start / stop (piece 3c)

    /// Starts a torrent: the engine's `resume()`.
    ///
    /// - Throws: `TorrentListError.unknownTorrent` if the session does not
    ///   know the id, or whatever the engine's `resume()` throws.
    func start(id: TorrentID) async throws {
        guard let torrent = await engine.torrent(id: id) else {
            throw TorrentListError.unknownTorrent(id)
        }
        try await torrent.resume()
    }

    /// Stops a torrent: `setAutoManage(false)` THEN `pause()` — in that
    /// order, the 2i-established pattern.
    ///
    /// Why not a bare `pause()`: `pause()` sets the paused flag but leaves
    /// `auto_managed` alone, so on a freshly added (auto-managed) torrent the
    /// state still reads `.queued` (paused && autoManaged), and libtorrent's
    /// queue manager is entitled to un-pause auto-managed torrents — the
    /// user's stop intent would not be observably honored. Clearing
    /// auto-manage first (which also removes the torrent from the queue
    /// manager's lists) makes the subsequent pause stick and read `.paused`.
    /// 2i's mutation M6 proved the ordering load-bearing. Do NOT "simplify"
    /// this to a bare `pause()`.
    ///
    /// - Throws: `TorrentListError.unknownTorrent` if the session does not
    ///   know the id, or whatever the engine throws.
    func stop(id: TorrentID) async throws {
        guard let torrent = await engine.torrent(id: id) else {
            throw TorrentListError.unknownTorrent(id)
        }
        try await torrent.setAutoManage(false)
        try await torrent.pause()
    }

    /// Pauses a torrent: the BARE engine `pause()`, with NO
    /// `setAutoManage(false)` preamble (contrast `stop(id:)`).
    ///
    /// The soft/hard distinction is the 2i/3c finding applied deliberately:
    /// a bare pause leaves the torrent auto-managed, so it reads `.queued`
    /// and libtorrent's queue manager is entitled to un-pause it. That is
    /// exactly what Pause means here — a temporary, queue-respecting pause —
    /// while Stop is the hard "keep it down" action. Do NOT merge the two.
    ///
    /// - Throws: `TorrentListError.unknownTorrent` if the session does not
    ///   know the id, or whatever the engine throws.
    func pause(id: TorrentID) async throws {
        guard let torrent = await engine.torrent(id: id) else {
            throw TorrentListError.unknownTorrent(id)
        }
        try await torrent.pause()
    }

    // MARK: Polling (piece 3c)

    /// The ~1 s refresh timer, or `nil` when not polling. Main-actor only.
    private var pollTimer: Timer?

    /// Starts the GUI refresh timer: every ~1 s it calls `refreshStatuses()`
    /// on the main actor. Idempotent — calling it while already polling
    /// replaces the existing timer.
    ///
    /// The timer is GUI-only sugar: the selftests call `refreshStatuses()`
    /// directly and assert on bounded polls, never on timer timing.
    func startPolling() {
        stopPolling()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) {
            [weak self] _ in
            // The timer fires on the main run loop; hop the async refresh
            // back onto the main actor (the view model's isolation).
            Task { await self?.refreshStatuses() }
        }
    }

    /// Stops the refresh timer, if running. Safe to call when not polling.
    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    // MARK: Refresh

    /// Re-reads the session's torrents and each row's status, updating the
    /// raw facts. Rows whose torrent has vanished from the session are
    /// dropped.
    ///
    /// `Torrent.status()` throws on a removed torrent; a removal racing this
    /// pass is a normal occurrence, not an error to surface — a torrent gone
    /// from the snapshot drops its row, and a status throw on a torrent still
    /// in the snapshot leaves the row unchanged (a later pass re-reads it, or
    /// drops it once it is gone from the session).
    func refreshStatuses() async {
        let sessionTorrents = await engine.torrents()
        var updated: [TorrentRow] = []
        updated.reserveCapacity(rows.count)
        for row in rows {
            guard sessionTorrents.keys.contains(row.id) else {
                // Vanished from the session: drop the row.
                continue
            }
            guard let torrent = sessionTorrents[row.id],
                  let status = try? await torrent.status() else {
                // status() threw (removal racing this pass, or a transient
                // query failure). Keep the row as-is; membership decides.
                updated.append(row)
                continue
            }
            updated.append(TorrentRow(
                id: row.id, name: status.name,
                progress: status.progress, state: status.state))
        }
        rows = updated
        // Prune the selection to surviving rows (improvement 2): a torrent
        // that vanished from the session must not stay selected.
        if !selection.isEmpty {
            let alive = Set(updated.map(\.id))
            selection = selection.intersection(alive)
        }
    }
}