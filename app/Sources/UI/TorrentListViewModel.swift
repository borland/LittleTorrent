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
//  - `start(id)` = engine `resume()` — or, on a STOPPED row, a re-add from
//    the library record with the saved resume blob (see `start(id:)`).
//  - `startPolling()`/`stopPolling()` — a ~1 s main-actor timer calling
//    `refreshStatuses()`, IDLE-GATED since the 2026-12-27 idle-CPU
//    requirement: the timer runs only while `pollNeedsToRun` (any row
//    active, queued, or not yet observed; an empty, all-paused, or
//    all-STOPPED library runs NO timer) and its refresh merges by EQUALITY
//    (an unchanged pass emits no objectWillChange). See the Polling
//    section's convergence audit. The timer is GUI-only sugar: tests call
//    `refreshStatuses()` directly and assert on bounded polls, never on
//    timer timing.
//  - Row enablement (start/stop/pause availability) is presentation and
//    lives in RowPresentation.swift.
//
// Improvement 2 (multi-selection) adds:
//  - `selection` — the published Set of selected torrent ids, set through
//    `setSelection(_:)` (the view binds it to the List's selection) and
//    PRUNED to surviving rows whenever rows leave the model (a removed
//    torrent, or one vanished from the session at a refresh pass), so the
//    selection never carries a stale id.
//  - Bulk `start(ids:)` / `stop(ids:)` / `pause(ids:)` /
//    `remove(ids:deleteFiles:)` — fail-fast loops over the single-id
//    methods (an empty id list is a successful no-op; on a failure the
//    ids before it have already been applied and the ones after it are
//    NOT processed — the error propagates to the caller).
//
// 🔴 PAUSE/STOP SEMANTICS (the 2026-12-27 user bug: "pause" re-queued and
// "stop" paused — inverted from what the words mean). The fix moves the
// soft/hard distinction to where the user reads it:
//  - `pause(id:)` = `setAutoManage(false)` THEN `pause()` — the OLD stop
//    sequence, now the Pause action: the torrent reads `.paused` and STAYS
//    paused until the user acts. Source-level reason the promotion race is
//    closed: libtorrent's auto-manager only ever considers torrents in its
//    auto-managed lists, and `torrent::update_state_list` (torrent.cpp @
//    the vendored commit) enters a torrent there ONLY when
//    `is_auto_managed() && !has_error()`; `session_impl::auto_manage_torrents`
//    (session_impl.cpp) then `set_paused(false)`s list members within the
//    active limits. A paused, NON-auto-managed torrent is in no list — the
//    queue manager never touches it, so the pause is observably final.
//  - `stop(id:)` = APP-LEVEL Stopped: `saveResumeData()` (the engine
//    persists the blob to the resume directory BEFORE the call returns —
//    handleResumeDataSaved writes it, then completes the continuation)
//    THEN `removeTorrent(id:, deleteFiles: false)` — the torrent leaves
//    the ENGINE's view entirely; the app keeps the library record and the
//    row shows `.stopped` (the new TorrentState case — libtorrent has no
//    stopped state, so Stopped is the app's own fact: "we know about this
//    partially-completed torrent, it is out of the engine's hands").
//    FILES ARE NEVER DELETED by Stop; progress survives through the saved
//    blob. Failure behavior: a failed blob save THROWS and nothing is
//    removed (refuse — removing without the save would silently lose
//    progress made since the last blob); a failed removal after a
//    successful save also throws, with the blob safely on disk and the
//    torrent still in the engine (retry-safe). Stop on an already-stopped
//    row is an idempotent no-op.
//  - `start(id:)` on a Stopped row re-adds from the record (source +
//    resume blob, `paused: false`, then `resume()` enforcement — the
//    bridge ORs a blob's paused flag on re-add and never clears it).
//  - `remove(id:)` on a Stopped row skips the engine call (there is no
//    engine membership to remove) and drops the record + blob; the
//    deleteFiles case is an honest documented limitation (see the method).
// Both `pause(id:)` and `stop(id:)`'s engine sequences are async-inside-
// libtorrent; the ORDER inside each is load-bearing (2i mutation M6:
// auto-manage OFF before pause, else the state reads `.queued`; blob save
// before removal, else progress is lost). Do not "simplify" either.

// Piece 5b adds the save-path provider and the filter/sort pipeline:
//  - Save-path plumbing (resolution 3): the save location is an injected
//    `savePathProvider` closure evaluated INSIDE add/addMagnet at ADD TIME —
//    never cached at init — `testProviderEvaluatedAtAddTimeNeverCached`
//    pins liveness in unit form (the retired `savepath` scenario's check
//    2; 5b mutation M1 targets it). An explicit per-add `savePath:`
//    argument overrides the provider — explicit wins, else provider (5b
//    mutation M2 targets it; the `addremove` selftest's per-add savePath
//    echo proves it against the real engine). The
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
//
// The quit/restart persistence requirement (improvements.md 2026-12-26)
// adds the LIBRARY mirror: an optional injected `TorrentLibraryStore`
// (nil = persistence off, pure tests). Every add/remove/start/stop/pause
// mutation is mirrored to the store (see the hooks at each method and
// `restoreLibrary()`/`persistTorrentStates()` — the restore and quit-path
// snapshot sides). The store itself, its format, and its durability story
// live in TorrentLibrary.swift.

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
/// The rate/peer fields (column-headers requirement) carry the SAME raw
/// facts `TorrentStatus` already exposes (`downloadRate`, `uploadRate`,
/// `peerCount`, `seedCount` — no engine-surface change was needed). They
/// default to 0 so every pre-existing memberwise construction site (tests,
/// `appendRow`) keeps compiling: like `progress`'s 0.0 default, 0 means
/// "no refresh pass has observed a value yet" OR "the engine reports zero"
/// — the row model does not distinguish the two, matching how the existing
/// fields behave for a fresh row.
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
    /// The directory the torrent's files live in ("Open Containing
    /// Folder", 2026-12-27). Seeded at APPEND time from the same
    /// `TorrentAddOptions.savePath` the engine was given (add/addMagnet/
    /// restoreLibrary all know it — no engine-surface change was needed;
    /// the frozen `TorrentStatus.savePath` is the same fact), and kept
    /// fresh by the 1 s refresh pass from `TorrentStatus.savePath` — the
    /// engine remains the source of truth. `nil` means "not known" (a row
    /// constructed without one — tests, or a hypothetical future row
    /// source); `OpenContainingFolder.isEnabled` derives its nil case
    /// from exactly this.
    var savePath: URL? = nil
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

    /// The persisted torrent library (quit/restart persistence requirement):
    /// every add/remove/state mutation is mirrored here, and `restoreLibrary()`
    /// re-adds the persisted list at launch. Optional — nil disables all
    /// library persistence (pure tests, and any caller that predates the
    /// feature); every hook below is a no-op on nil.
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
        let options = TorrentAddOptions(savePath: savePath ?? savePathProvider())
        let id = try await engine.addTorrent(data: torrentData, options: options)
        appendRow(id: id, savePath: options.savePath)
        // Library persistence: the record is written ONLY after the engine
        // accepted the add (same rule as the row — a failed add persists
        // nothing), with the add-time state: not paused, auto-managed (the
        // defaults a fresh add carries). Later state changes update the
        // record via the start/stop/pause hooks and the quit-path snapshot.
        libraryStore?.upsert(TorrentLibraryRecord(
            id: id, source: .torrentFile(torrentData),
            savePath: options.savePath, name: "",
            paused: false, autoManaged: true))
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
        let options = TorrentAddOptions(savePath: savePath ?? savePathProvider())
        let id = try await engine.addMagnet(link: link, options: options)
        appendRow(id: id, savePath: options.savePath)
        // Library persistence: same rule as `add` — the magnet link is the
        // durable re-add input, written only after the engine accepted.
        libraryStore?.upsert(TorrentLibraryRecord(
            id: id, source: .magnet(link),
            savePath: options.savePath, name: "",
            paused: false, autoManaged: true))
        return id
    }

    /// Appends the row for a successfully accepted add/restore. The save
    /// path is carried on the row from the start ("Open Containing
    /// Folder", 2026-12-27): every caller knows the `TorrentAddOptions.
    /// savePath` it handed the engine, so no row is ever appended without
    /// one (the `TorrentRow.savePath` nil case is for test-constructed
    /// rows only — see the field's doc).
    private func appendRow(id: TorrentID, savePath: URL) {
        guard !rows.contains(where: { $0.id == id }) else { return }
        rows.append(TorrentRow(id: id, name: "", progress: 0.0, state: nil,
                               savePath: savePath))
        // Idle-CPU poll gate: the fresh row's nil state is "unknown = ON",
        // so an add into an idle (or empty) library arms the timer here —
        // convergence-audit path 1 (startPolling's doc).
        updatePollGate()
    }

    // MARK: Removing

    /// Removes a torrent from the session and, on success, drops its row.
    ///
    /// STOPPED rows (2026-12-27 pause/stop fix) have NO engine membership —
    /// the engine call is skipped there (it would throw `torrentNotFound`,
    /// and the context menu legitimately offers Remove on a stopped row).
    /// DOCUMENTED LIMITATION: `deleteFiles: true` on a Stopped row CANNOT
    /// delete the files — enumerating them needs libtorrent's metadata,
    /// which Stop deliberately released (the record carries no file list).
    /// The files stay on disk, the limitation is reported on stderr, and
    /// the honest recovery is Start (re-add) → Remove & Delete Files.
    ///
    /// - Throws: if the removal fails — the row is KEPT in that case (the
    ///   error is surfaced to the caller; the list still reflects the
    ///   session).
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
        // A removed torrent cannot stay selected (improvement 2).
        selection.remove(id)
        // Idle-CPU poll gate: an all-held (paused/stopped) remainder
        // switches the timer OFF here (convergence-audit path 2).
        updatePollGate()
        // Library persistence: the record AND the engine's resume blob go
        // together — the list is the authority, so a removed torrent must
        // not come back on the next launch (TorrentLibraryStore.remove's
        // doc). Same rule as the row: only after the engine confirmed
        // (or, for a stopped row, after the skip decision above).
        libraryStore?.remove(id: id)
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

    // MARK: Global library totals + empty-state classification
    // (Minor Aesthetics, improvements.md 2026-12-27)

    /// 🔴 GLOBAL STATE — the status-bar/footer's aggregates, from the user's
    /// explicit tweak: "this status bar should always show the global state,
    /// irrespective of any filters applied to the table." This seam reads
    /// `rows` — the FULL library — and NEVER `visibleRows` (the filtered
    /// display list). The name is deliberate: `globalTotals`, not `totals`,
    /// so a future reader cannot mistake it for a per-view computation.
    /// `LibraryTotalsTests.testGlobalTotalsIgnoreNameAndStatusFilters` is
    /// the mutation pin: rewiring this to `visibleRows` fails that test by
    /// name. The math itself is the pure `LibraryAggregates.totals(for:)`
    /// (LibraryTotals.swift — its header records the same seam rule).
    ///
    /// TWO production consumers ride this seam (2026-12-27): the status-
    /// bar footer (TorrentListView.swift) and the DOCK-Badge overlay
    /// (DockBadge.swift — `DockBadgeController.refresh()` reads it; a
    /// filter hiding every torrent must not hide the dock speeds either,
    /// the same global rule). No parallel totals computation exists for
    /// either consumer.
    var globalTotals: LibraryTotals {
        LibraryAggregates.totals(for: rows)
    }

    /// Which empty-state chrome the list area shows (Minor Aesthetics'
    /// "Blank Canvas" fix), or nil when the visible list has content:
    /// `.libraryEmpty` (nothing added yet) vs `.noFilterMatch` (the filters
    /// hide every torrent) — the two honest cases, kept distinct by
    /// `EmptyListState.classify` over the REAL derived counts. The view
    /// (TorrentListView.swift) renders the matching ContentUnavailableView;
    /// it holds no classification logic of its own.
    var emptyListState: EmptyListState? {
        EmptyListState.classify(
            rowsCount: rows.count, visibleCount: visibleRows.count)
    }

    // MARK: Start / stop / pause (piece 3c; semantics fixed 2026-12-27)

    /// Starts a torrent.
    ///
    /// Two paths (2026-12-27 pause/stop fix):
    ///  - the torrent is IN the engine: `resume()` — unchanged;
    ///  - the row is STOPPED (no engine membership): RE-ADD from the
    ///    library record — the persisted source + the engine's saved resume
    ///    blob (`resumeData`), `paused: false`, then `resume()`
    ///    enforcement (the bridge ORs a blob's paused flag on re-add and
    ///    never clears it — a blob saved while the torrent was paused would
    ///    otherwise override the user's start intent; the same enforcement
    ///    `restoreLibrary` applies). The blob-less retry falls back exactly
    ///    as restore does (a stale/corrupt blob must not cost the torrent).
    ///    `.part` names survive the round-trip through the blob's
    ///    `mapped_files` — the re-add's naming pass plans nothing (already
    ///    correct; the idempotence the engine's add-time pass documents).
    ///    The row's state returns to `nil` (unknown = poll ON) so the next
    ///    refresh pass populates the live state from the engine; name and
    ///    progress keep their last-observed values.
    ///
    /// - Throws: `TorrentListError.unknownTorrent` if the id addresses
    ///   nothing — neither an engine torrent nor a stopped ROW with a
    ///   persisted record (a stopped row whose record is missing cannot be
    ///   re-added: there is no durable source to re-add FROM). Or whatever
    ///   the engine's `resume()`/add throws.
    func start(id: TorrentID) async throws {
        if let torrent = await engine.torrent(id: id) {
            try await torrent.resume()
            // Library persistence: the user's start intent is mirrored the
            // moment it lands, so an unclean exit before the next quit-path
            // snapshot still restores the torrent as running.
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
            // Both the blob-carrying and the blob-less add failed: the row
            // stays Stopped (the honest state — nothing changed engine-
            // side) and the record stays stopped. The failure propagates.
            throw TorrentListError.reAddFailed(id)
        }
        // Enforce running (same reasoning as restoreLibrary: the re-add
        // options say paused:false, but a paused-flagged blob is ORed in).
        if let torrent = await engine.torrent(id: reAddedID) {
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
        // moment the re-add lands.
        updateLibraryRecord(id: id) {
            $0.stopped = false
            $0.paused = false
        }
    }

    /// Stops a torrent: app-level STOPPED (2026-12-27 pause/stop fix).
    ///
    /// Sequence (each order load-bearing — see the file header):
    ///  1. `saveResumeData()` — the engine persists the blob to the resume
    ///     directory BEFORE this call returns (the alert handler writes the
    ///     file, then completes the continuation), so progress survives the
    ///     removal that follows. A FAILED save THROWS and NOTHING is
    ///     removed: refuse, do not remove — removing without the save would
    ///     silently lose every piece downloaded since the last blob.
    ///  2. `removeTorrent(id:, deleteFiles: false)` — the torrent leaves
    ///     the engine's view; the FILES stay on disk under whatever names
    ///     they have (`.part` included — the torrent was incomplete). A
    ///     failed removal also throws, with the blob safely persisted and
    ///     the torrent still in the engine: retry-safe.
    ///  3. The row shows `.stopped` with honest-zero rates/peers (no
    ///     engine presence — nothing to report; name/progress/savePath keep
    ///     their last-observed facts, which remain true of the data on
    ///     disk). The record is mirrored `stopped=true, paused=true`
    ///     (`autoManaged` is meaningless without engine presence and is
    ///     kept as-is, not invented).
    ///
    /// Stop on an already-stopped row is an idempotent NO-OP (the UI
    /// disables it there; the programmatic path — AE — answers success).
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
        // observe the engine's post-removal absence while this function is
        // still suspended (the row is not yet `.stopped`, so the stopped
        // guards in refreshStatuses phase 2 do not cover it), and the pass's
        // membership rule would then drop the row — losing it from the UI
        // while the record stays. If that happened, step 3 re-appends the
        // row from this capture (self-healing; the record write is
        // unaffected — records are independent of rows).
        let priorRow = rows.first(where: { $0.id == id })
        // 1. Blob save FIRST (the ordering that keeps progress). The
        //    returned blob is the engine's own auto-persisted file's
        //    content — deliberately unused here; the disk write is the
        //    point.
        _ = try await torrent.saveResumeData()
        // 2. Remove from the engine, files stay.
        try await engine.removeTorrent(id: id, deleteFiles: false)
        // 3. Row + record (synchronous — no await between the removal's
        //    success and these writes, so the main actor keeps them atomic
        //    against every other mutation).
        if let index = rows.firstIndex(where: { $0.id == id }) {
            rows[index].state = .stopped
            rows[index].downloadRate = 0
            rows[index].uploadRate = 0
            rows[index].peerCount = 0
            rows[index].seedCount = 0
        } else if let prior = priorRow {
            // Dropped mid-pass by a refresh that saw the removal but not
            // yet this write: re-append from the capture, in the stopped
            // state with honest-zero rates (the fresh-row defaults; the
            // capture's name/progress/savePath remain true). The save-path
            // fallback keeps appendRow's "no row without a save path"
            // contract for the (test-constructed, path-less) nil case.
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
    /// order (2026-12-27 pause/stop fix; the old stop sequence, now Pause).
    ///
    /// Why not a bare `pause()`: `pause()` sets the paused flag but leaves
    /// `auto_managed` alone, so on a freshly added (auto-managed) torrent the
    /// state still reads `.queued` (paused && autoManaged), and libtorrent's
    /// auto-manager is ENTITLED to un-pause it (session_impl's
    /// auto_manage_torrents resumes its list's paused members within the
    /// active limits) — the user's pause intent would not be observably
    /// honored. Clearing auto-manage first removes the torrent from the
    /// queue manager's lists (torrent.cpp update_state_list: only
    /// auto-managed torrents enter them), so the subsequent pause sticks,
    /// reads `.paused`, and STAYS until the user acts. 2i's mutation M6
    /// proved the ordering load-bearing. Do NOT "simplify" this to a bare
    /// `pause()`.
    ///
    /// - Throws: `TorrentListError.unknownTorrent` if the session does not
    ///   know the id (a STOPPED row has no engine membership — pausing it
    ///   is meaningless and the UI disables it there), or whatever the
    ///   engine throws.
    func pause(id: TorrentID) async throws {
        guard let torrent = await engine.torrent(id: id) else {
            throw TorrentListError.unknownTorrent(id)
        }
        try await torrent.setAutoManage(false)
        try await torrent.pause()
        // Library persistence: the pause intent (paused AND out of the
        // queue manager's hands — it stays paused until the user acts) is
        // mirrored immediately, exactly as the old stop was.
        updateLibraryRecord(id: id) {
            $0.paused = true
            $0.autoManaged = false
        }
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

    // MARK: Library persistence (quit/restart requirement)

    /// Applies a mutation to the persisted record for `id`, if the library
    /// store exists and knows the id. A record that is not there (a torrent
    /// added by a store-less session, or one whose write failed) is NOT
    /// created — these hooks only ever UPDATE, so a missing record stays
    /// missing rather than being resurrected with half-true fields.
    private func updateLibraryRecord(
        id: TorrentID, _ mutate: (inout TorrentLibraryRecord) -> Void
    ) {
        guard let store = libraryStore else { return }
        var records = store.load()
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        mutate(&records[index])
        store.save(records)
    }

    /// Re-adds the persisted library at launch — the quit/restart
    /// requirement's restore side. Called by the composition root
    /// (AppSessionHolder.bootstrap) after the view model is attached, and
    /// ONLY on the GUI path (the holder guards it off the test path, the
    /// same discipline PreferencesHolder applies: a hosted test run must
    /// never re-add the user's REAL library).
    ///
    /// Per record:
    ///  - the add source is re-submitted (`.torrent` bytes or the magnet
    ///    link) with the record's savePath, the persisted `paused` flag,
    ///    and the engine's auto-persisted resume blob (when one exists —
    ///    a fresh add or an unclean exit may not have one);
    ///  - a re-add that FAILS is retried once WITHOUT the resume blob (a
    ///    stale/corrupt blob must not cost the user the torrent — the
    ///    engine's read_resume_data rejects what it cannot use); a record
    ///    that fails both ways is skipped this launch and KEPT (a silently
    ///    dropped record would lose the torrent permanently; the stderr
    ///    line names it);
    ///  - after a successful add: the row is appended; `autoManaged == false`
    ///    (a Pause — the torrent is out of the queue manager's hands and
    ///    stays paused until the user acts) is re-applied via
    ///    setAutoManage(false); and
    ///    `paused == false` is ENFORCED via resume() — the bridge ORs the
    ///    paused flag from the resume blob on re-add and never clears it,
    ///    so a blob claiming "paused" would otherwise override a record
    ///    that says "running" (the crash-inconsistency case).
    ///
    /// STOPPED records (2026-12-27 pause/stop fix) are the deliberate
    /// exception: they are NOT re-added to the engine at all — a Stopped
    /// torrent's defining fact is that it is out of the engine's view, and
    /// a restart must not quietly re-queue it. The row is restored directly
    /// in the `.stopped` state (name from the record; progress degrades to
    /// the 0.0 honest default — the record does not persist progress, and
    /// the true value lives in the resume blob, which the row reads through
    /// the engine only once Started again). Started rows come back with the
    /// count below; stopped rows count as restored too (they ARE restored —
    /// to the library view, just not to the engine).
    ///
    /// - Returns: the number of records restored (re-added to the engine,
    ///   or restored as stopped rows).
    @discardableResult
    func restoreLibrary() async -> Int {
        guard let store = libraryStore else { return 0 }
        var restored = 0
        for record in store.load() {
            if record.stopped {
                // Stopped: the row is restored WITHOUT an engine add (the
                // restart-stays-stopped semantics). State is set on the
                // appended row directly — no engine lookup, no awaits
                // between append and the state write beyond appendRow
                // itself (synchronous).
                appendRow(id: record.id, savePath: record.savePath)
                if let index = rows.firstIndex(where: { $0.id == record.id }) {
                    rows[index].state = .stopped
                    rows[index].name = record.name
                }
                // appendRow armed the gate for the fresh (nil-state) row;
                // re-evaluate now that the state is the static .stopped —
                // an all-stopped restore must leave the timer OFF.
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
            // State re-application (see the method doc for why each step
            // exists). Best-effort: a failed re-apply leaves the engine's
            // own restore semantics in place rather than dropping the row.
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

    /// The quit-path snapshot: refreshes every record's state from the live
    /// session, writes the library, THEN requests fresh resume blobs under
    /// its bound (the order is load-bearing — see step 2 below).
    /// Called by the composition root's termination hook
    /// (AppSessionHolder.persistForTermination) — never throws. The one
    /// stage that can be genuinely slow is the blob saves (they wait on
    /// libtorrent alerts) — that stage is budget-bounded; the status reads
    /// are light synchronous queries.
    ///
    /// Per torrent:
    ///  - `status()` supplies name / savePath / paused (`!state.isActive`) /
    ///    autoManaged; a torrent whose status throws (removed mid-snapshot,
    ///    or a transient failure) keeps its previous fields — the record is
    ///    never dropped for a status hiccup;
    ///  - STOPPED records (2026-12-27 pause/stop fix) fall out of the
    ///    status refresh the same way: a stopped torrent has NO engine
    ///    presence, so the `engine.torrent(id:)` lookup misses and the
    ///    `guard ... else { continue }` keeps the record EXACTLY as Stop
    ///    wrote it (`stopped=true, paused=true`) — the quit path never
    ///    un-stops or re-queues a stopped record, and the blob-save loop
    ///    skips it the same way (its blob is already on disk from the Stop
    ///    itself);
    ///  - `saveResumeData()` is requested for EVERY torrent CONCURRENTLY,
    ///    under a bounded overall budget (default 5 s): the engine's own
    ///    per-request timeout fails a missing alert, and the bound keeps a
    ///    non-responsive libtorrent from stalling the quit — the recorded
    ///    pain point (Transmission's 30 s quit hang). A failed/abandoned
    ///    save leaves the PREVIOUS blob in place (the engine writes the
    ///    blob file only when the alert lands), so the worst case degrades
    ///    to a stale-but-valid resume, never to a corrupt one;
    ///  - the library file is written ONCE — after the state refresh and
    ///    BEFORE the blob saves (one atomic write for the whole list; the
    ///    membership/state must survive even if a blob save hangs to the
    ///    budget and the quit proceeds without it).
    ///
    /// - Returns: the records as persisted (tests assert on these; the
    ///   on-disk truth is the file they were written from).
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
        // 2. Write the refreshed records BEFORE the blob saves: the list
        //    membership/state must survive even if a blob save hangs to the
        //    budget and the quit proceeds without it.
        store.save(records)
        // 3. Request fresh resume blobs concurrently under the bound.
        //    Each child polls its own completion flag against a shared
        //    deadline (the pattern SelfTest.waitForMainActorFlag uses, in
        //    async form): the engine call itself may outlive the budget —
        //    its continuation is failed by the engine's own registry
        //    timeout — but the QUIT does not wait for it.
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

    // MARK: Polling (piece 3c; IDLE-GATED 2026-12-27)

    /// The ~1 s refresh timer, or `nil` when not polling. Main-actor only.
    private var pollTimer: Timer?

    /// Whether the refresh timer is currently scheduled. Internal (not
    /// private) for the gate unit pins — observing the gate's DECISION, not
    /// timer timing (the house rule: tests never assert on timer timing).
    var isPolling: Bool { pollTimer != nil }

    /// The poll gate's predicate (idle-CPU requirement, 2026-12-27: "only
    /// run this timer when there is at least one active torrent"). Reads the
    /// rows' OWN state facts — zero engine cost. The rule, and why each
    /// case lands where it does:
    ///  - EMPTY library -> OFF. Nothing to observe; the first add re-arms
    ///    (see the convergence audit on `updatePollGate`).
    ///  - Every row DEFINITIVELY idle (`.paused` — paused AND not
    ///    auto-managed, which libtorrent's queue manager never starts — or
    ///    `.stopped`, the app-level state with NO engine presence at all:
    ///    a stopped torrent's row is static until the user Starts it) ->
    ///    OFF. This is the idle win.
    ///  - ANY other row -> ON:
    ///    - `.downloading`/`.seeding`/transitional states: the house
    ///      `TorrentState.isActive` set — the requirement's "active
    ///      torrent" (seeding INCLUDED: its rates change, the user's
    ///      wording).
    ///    - `.queued`: queue-ELIGIBLE — libtorrent may promote it with no
    ///      user action (a finishing download frees a slot). A gate that
    ///      ignored queued rows could never observe its own promotion —
    ///      OFF here would starve the UI (see the convergence audit).
    ///    - `nil` state: UNKNOWN (a fresh row whose first refresh pass has
    ///      not landed) — unknown is never idle; ON until observed.
    /// 🔴 GLOBAL-STATE discipline: reads `rows` (the FULL library), never
    /// `visibleRows` — a filter hiding every active torrent must not stop
    /// the poll (the footer's seam rule, LibraryTotals.swift).
    var pollNeedsToRun: Bool {
        !rows.isEmpty
            && rows.contains { $0.state != .paused && $0.state != .stopped }
    }

    /// Starts the GUI refresh machinery (piece 3c's contract, re-shaped by
    /// the idle-CPU gate): ARMS the ~1 s refresh timer IF `pollNeedsToRun`
    /// holds, and re-evaluates the gate on every later row change — the
    /// timer self-cancels when the library goes definitively idle (the end
    /// of `refreshStatuses`) and self-arms when it comes back (any mutation
    /// or refresh re-evaluates). Idempotent: calling it while the gate is
    /// ON keeps the existing timer (no restart churn).
    ///
    /// 🔴 CONVERGENCE AUDIT (every path that changes state OUTSIDE the
    /// poll, and how the UI still converges — the gate's wake web):
    ///  1. add/addMagnet (GUI, AE, restoreLibrary): `appendRow` re-evaluates
    ///     the gate — the fresh row's nil state is "unknown = ON", so the
    ///     timer arms; the engine's add alert ALSO wakes a refresh sooner
    ///     (the attach() handler).
    ///  2. remove: the row is dropped here; the gate re-evaluates (an
    ///     all-held remainder — every remaining row paused or stopped —
    ///     switches the poll OFF — correct: the removed torrent is gone
    ///     from every observer).
    ///  3. start/stop/pause (single + bulk): the ENGINE-side wake carries
    ///     convergence — every one of these routes through a LibTorrent
    ///     mutation that re-arms the engine's gated alert loop
    ///     (LibTorrentEngine's wake-on-mutation), whose drained alerts
    ///     deliver EngineEvents to the attach() handler, whose wake-up
    ///     refresh lands the new state in the rows, whose gate re-evaluation
    ///     arms this timer when the row turns active/queued.
    ///  4. Engine-internal transitions (download completion, queue
    ///     promotion by libtorrent's queue manager with NO user action):
    ///     the promoting/finishing torrent was active or queued -> in the
    ///     engine's attention set -> its drain is running -> the transition
    ///     posts state_changed_alert -> drained -> event -> wake-up refresh
    ///     -> rows update -> THIS gate re-evaluates. The promotion chain:
    ///     the finishing download is active (gate ON, poll running) at the
    ///     moment it completes; libtorrent promotes the queued torrent; the
    ///     promotion alert wakes a refresh that shows it; the promoted
    ///     downloader is active, so the gate stays ON. No link in the chain
    ///     depends on a timer that could have been off.
    ///  5. Library restore at launch: restoreLibrary -> appendRow per record
    ///     -> gate ON (nil states) -> the first tick populates.
    /// The ~1 s interval itself is unchanged and pinned by
    /// `testPollingTimerFiresRefreshWithoutManualCall`; the gate's decision
    /// table is pinned by `testPollGatePredicateOverRowStates` and
    /// `testStartPollingArmsTimerOnlyWhenLibraryNeedsIt`.
    func startPolling() {
        updatePollGate()
    }

    /// Stops the refresh timer, if running. Safe to call when not polling.
    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// The gate's arm/disarm half (idle-CPU gating): arms the ~1 s timer
    /// when `pollNeedsToRun` holds and no timer exists; disarms when it does
    /// not. Called from every point that can flip the predicate — the end
    /// of `refreshStatuses`, `appendRow`, `remove`, `startPolling` — and
    /// from the timer's own fire path via the refresh it triggers. The
    /// timer's closure re-enters `refreshStatuses`, whose gate call may
    /// invalidate the firing timer (all-held library observed — every row
    /// paused or stopped): self-invalidation inside a Timer closure is
    /// legal and is exactly the intended OFF transition.
    private func updatePollGate() {
        if pollNeedsToRun {
            guard pollTimer == nil else { return }
            pollTimer = Timer.scheduledTimer(
                withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                // The timer fires on the main run loop; hop the async
                // refresh back onto the main actor (the view model's
                // isolation).
                Task { await self?.refreshStatuses() }
            }
        } else {
            stopPolling()
        }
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
    ///
    /// 🔴 RACE INVARIANT (the 2026-12-27 intermittent "vanished magnet"
    /// bug): this pass must NEVER drop — or fail to update — a row that a
    /// concurrent add appended WHILE the pass was suspended at an engine
    /// await. The pre-fix code rebuilt `rows` wholesale from its own
    /// pass-start captures and assigned last (`rows = updated`); a row
    /// appended mid-pass (the magnet add landing between the `torrents()`
    /// snapshot and the final assignment) was silently squashed — and
    /// because later passes only ever iterate `rows`, the loss was
    /// PERMANENT until relaunch (the torrent kept downloading in the
    /// engine; library restore brought the row back on restart). The
    /// invariant is now structural, in three parts:
    ///  1. Membership drops apply ONLY to rows that existed at PASS START
    ///     (`startingRows`, captured BEFORE the `torrents()` await). A
    ///     snapshot's silence is NOT evidence of absence for a row added
    ///     after the snapshot was taken — its add completed after the
    ///     snapshot, so the next pass is the one that judges it.
    ///  2. Status updates land only on rows still PRESENT — a torrent
    ///     removed mid-pass is never resurrected by the pass's stale
    ///     snapshot (the mirror-image zombie hazard).
    ///  3. The merge — reading `rows` to writing it — is fully
    ///     SYNCHRONOUS: every engine await happens in phase 1, before the
    ///     merge, so no add or remove can interleave with the merge itself.
    /// Pinned deterministically by the three race tests in
    /// TorrentListViewModelTests ("Refresh/add race" section).
    ///
    /// 🔴 STOPPED guards (2026-12-27 pause/stop fix): a `.stopped` row is
    /// ABSENT from the engine BY DEFINITION (stop = saveResumeData +
    /// removeTorrent), so the generic membership rule — "not in the
    /// snapshot -> drop the pass-start row" — would delete every stopped
    /// row on the next pass, and a stale phase-1 status (fetched before
    /// the user's stop landed) would overwrite the row's `.stopped` state
    /// with the torrent's last live state. Both hazards are closed
    /// SYNCHRONOUSLY in phase 2 (no await added, no new `rows =` write
    /// site — the invariant's three parts are untouched):
    ///  (a) the status-update loop skips a merged row whose CURRENT state
    ///      is `.stopped` (stopped during phase 1 — its phase-1 status is
    ///      stale by definition);
    ///  (b) the drop loop skips a pass-start row that was ALREADY
    ///      `.stopped` (stopped before the pass — its absence from the
    ///      snapshot is the expected state, not evidence of removal);
    ///  (c) the drop loop also skips a pass-start row that BECAME
    ///      `.stopped` during phase 1 (the pass-start capture shows the
    ///      pre-stop state; the merged row shows the truth).
    /// All three are pinned by the stopped-row refresh tests in
    /// TorrentListViewModelTests.
    func refreshStatuses() async {
        // Phase 0: the pass-start membership frame, captured BEFORE the
        // snapshot await (invariant 1 — a row appended after this point is
        // not this pass's to judge).
        let startingRows = rows
        let sessionTorrents = await engine.torrents()
        // Phase 1 (async — every engine await lives HERE): fetch each
        // pass-start row's status. A row missing from the snapshot is
        // recorded for the drop in phase 2, not skipped silently.
        var refreshed: [(id: TorrentID, row: TorrentRow)] = []
        refreshed.reserveCapacity(startingRows.count)
        for row in startingRows {
            guard sessionTorrents.keys.contains(row.id) else {
                // Not in the snapshot: a membership-drop CANDIDATE — but
                // only for a row that existed at pass start (invariant 1).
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
                // Column-headers requirement: the rate/peer facts ride the
                // same 1 s refresh pass as name/progress/state — a rate
                // change is visible on the next tick (no separate polling
                // path).
                downloadRate: status.downloadRate,
                uploadRate: status.uploadRate,
                peerCount: status.peerCount,
                seedCount: status.seedCount,
                // "Open Containing Folder" (2026-12-27): the save path
                // rides the same pass — the engine's `TorrentStatus.
                // savePath` is the source of truth (the append-time seed
                // is corrected here if the engine ever reports a
                // different directory; nothing in the app moves torrents,
                // so in practice this is a stable re-read).
                savePath: status.savePath)))
        }
        // Phase 2 (FULLY SYNCHRONOUS — invariant 3): start from the CURRENT
        // rows (including anything appended or removed while phase 1 was
        // suspended), apply the status updates in place (invariant 2: a row
        // removed mid-pass is not resurrected), then apply the membership
        // drops for pass-start rows the snapshot does not know (invariant
        // 1). No await between the read of `rows` and this assignment.
        var merged = rows
        for entry in refreshed {
            if let index = merged.firstIndex(where: { $0.id == entry.id }) {
                // Stopped guard (a): the entry's status was fetched in
                // phase 1; if the row is `.stopped` NOW (the user stopped
                // mid-pass), that status predates the stop and must not
                // overwrite the app-level fact. Synchronous read of `rows`
                // via `merged` — invariant 3 intact.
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
        // IDLE-CPU equality gate (2026-12-27 requirement: "Only update the
        // UI rows which have changed, using equatable"): the assignment —
        // and with it the @Published objectWillChange emission every view
        // re-renders for — happens ONLY when the merge actually changed
        // something. TorrentRow is already Equatable; the comparison is one
        // array-equality pass (cheap next to the engine round-trips this
        // pass already paid). An unchanged pass still did its phase-1 reads
        // (the engine remains the source of truth) — it simply does not
        // churn the UI. Pinned by
        // testUnchangedRefreshEmitsNoObjectWillChange.
        // 🔴 The gate lives INSIDE the synchronous phase 2: no await added,
        // no new `rows =` write site, the race invariant's three parts
        // untouched.
        if merged != rows {
            rows = merged
        }
        // Prune the selection to surviving rows (improvement 2): a torrent
        // that vanished from the session must not stay selected. Equality-
        // gated the same way — an unchanged pass must not emit for this
        // either (@Published fires willSet on EVERY set, equal or not).
        if !selection.isEmpty {
            let alive = Set(merged.map(\.id))
            let pruned = selection.intersection(alive)
            if pruned != selection {
                selection = pruned
            }
        }
        // Idle-CPU poll gate: re-evaluate AFTER the merge (the rows this
        // pass just converged are the freshest facts the predicate can
        // read — e.g. the last active torrent observed seeding->paused
        // switches the timer OFF here; a newly observed downloader switches
        // it ON). See startPolling's convergence audit.
        updatePollGate()
    }
}

/// A lock-guarded one-shot flag: the bounded-wait primitive
/// `persistTorrentStates` uses to poll a saveResumeData completion against
/// its deadline. Same pattern as SelfTest's SyncFlag (lock-guarded,
/// `@unchecked Sendable`), defined here because the quit path must not drag
/// in the harness's machinery.
final class CompletionFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
