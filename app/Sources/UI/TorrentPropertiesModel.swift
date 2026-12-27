// LittleTorrent — app layer: the Properties sub-window's data model.
//
// Boundary discipline: this lives in app/Sources/UI/ and must never name a
// bridge type — only EngineLibtorrent/ touches the bridge. It depends only
// on the frozen Engine value types and an injected torrent-lookup closure
// (every external effect is injectable, so unit tests drive the model
// against a fake engine with no libtorrent, no bridge, no window).
//
// WHAT THIS MODEL IS: one torrent's live "properties" facts — the status
// snapshot plus the three per-torrent queries the window shows (contents,
// piece status, piece availability). It is the Properties window's single
// source of truth; the view (TorrentPropertiesView.swift) is thin over it.
//
// Facts worth knowing (verified against the vendored libtorrent @ f842b09
// and the frozen protocol):
//
//  1. Availability zero states, mirrored by the snapshot:
//      - nil = the query failed or the torrent has no metadata (the bridge
//        returns nil and the engine throws — same shape as files/pieces);
//      - EMPTY = the honest "engine is not tracking availability" answer
//        — libtorrent has no piece picker then: the torrent is
//        complete/seeding (maybe_done_flushing drops the picker) or seed
//        mode is on (init() never builds a picker). A merely paused/queued
//        torrent HAS a picker and answers with zeros. Empty is a REAL
//        answer, never nil.
//     The whole-torrent SCALAR `TorrentStatus.availability` REMAINS
//     bridge-hardcoded 0.0 and is still not displayed: populating it
//     honestly would mean the mean of per-piece counts, which reads 0 for
//     exactly the seeding/complete torrents where the protocol's "0.0 when
//     unknown" would then lie about a healthy torrent — the ambiguity is
//     recorded for a future decision, not guessed here.
//
//  2. THE PIECE GRID HAS EXACTLY TWO COLORS — green (present) and white
//     (absent). libtorrent's richer per-piece vocabulary (piece_picker's
//     block states, aux_/piece_picker.hpp) is COLLAPSED BY THE BRIDGE into
//     the one-byte-per-piece presence bitmap (0 = absent, 1 = fully
//     present locally, downloaded and hash-checked). The frozen surface
//     offers exactly two representable states; the collapse is documented
//     here and in PieceCellColor (TorrentPropertiesView.swift).
//
// REFRESH CONTRACT (the window's liveness story):
//  - The view drives `refresh()` from a `.task` loop at the SAME ~1 s
//    cadence as the list's polling timer — but as structured concurrency,
//    not a Timer: this model's lifetime is the WINDOW's, and `.task`
//    cancels automatically when the window closes or the target torrent
//    changes (a Timer would need manual invalidation and could outlive the
//    window). Event wake-ups are deliberately NOT wired: the engine
//    exposes ONE event handler (the list view model's `attach()` owns it —
//    `setEventHandler` REPLACES), so the properties window polls instead
//    of competing for the handler.
//  - The lookup returning nil (torrent removed, id never known, or the
//    session not up yet) publishes `.absent` — and KEEPS POLLING: absence
//    is never terminal, so a torrent that reappears (e.g. library restore)
//    self-heals on a later pass. A STOPPED torrent lands here
//    deliberately: Stop removes it from the engine's view, so the lookup
//    misses and the window shows the honest `.absent` — Starting it
//    (re-add) self-heals the window.
//  - A torrent that IS in the session but whose `status()` throws keeps
//    the LAST observation — it never fabricates `.absent` for a present
//    torrent.
//  - `files()` / `pieceStatus()` / `pieceAvailability()` throwing
//    publishes nil for THAT section only (the no-metadata case: the bridge
//    returns nil and the engine throws); the status snapshot still
//    publishes. The view distinguishes "metadata not fetched yet" from
//    "query failed" via `TorrentStatus.hasMetadata`.

import Foundation

// MARK: - Snapshot

/// One refresh pass's facts for the Properties window.
///
/// `files`, `pieces` and `availability` are optionals because each query
/// can fail independently (the no-metadata case makes ALL throw; a transient
/// failure can hit one alone). nil means "unavailable this pass" — never
/// "empty": an empty-but-present list is the real answer for a
/// metadata-bearing torrent with no files, and an empty-but-present
/// availability array is the real "engine is not tracking availability"
/// answer (no piece picker: complete/seeding, or seed mode).
struct TorrentPropertiesSnapshot: Equatable {
    /// The status snapshot this pass read (`Torrent.status()`).
    var status: TorrentStatus
    /// The file list (`Torrent.files()`), or nil when the query failed.
    var files: [TorrentFile]?
    /// The piece presence bitmap (`Torrent.pieceStatus()`), or nil when the
    /// query failed.
    var pieces: TorrentPieceStatus?
    /// The per-piece availability counts (`Torrent.pieceAvailability()`),
    /// or nil when the query failed. Empty-but-present is the real "not
    /// tracked" answer — never conflated with nil.
    var availability: [Int]?
}

/// The Properties window's content state, as published by the model.
enum TorrentPropertiesState: Equatable {
    /// The first refresh pass has not completed yet (or a pass so far has
    /// only ever seen transient failures — there is nothing to show and no
    /// absence to report).
    case loading
    /// Facts are available; the window renders them.
    case available(TorrentPropertiesSnapshot)
    /// The torrent is not in the session — removed, never known, or the
    /// session has not loaded it yet. NOT terminal: the view keeps polling
    /// and a later pass can return to `.available` (self-healing).
    case absent
}

// MARK: - Model

/// The Properties sub-window's data model: one torrent's live facts,
/// refreshed on demand by the view's `.task` loop (see the file header's
/// refresh contract).
///
/// `@MainActor` throughout (the published state feeds SwiftUI views; the
/// lookup closure is main-actor typed — the same isolation story as
/// TorrentListViewModel).
@MainActor
final class TorrentPropertiesModel: ObservableObject {

    /// The refresh cadence, in nanoseconds — 1 s, matching the list's
    /// polling timer (TorrentListViewModel.startPolling). The view's loop
    /// sleeps this between passes.
    nonisolated static let refreshIntervalNanoseconds: UInt64 = 1_000_000_000

    /// The published content state (see the file header's refresh contract).
    /// Starts `.loading`: the first pass has not run yet, and the window
    /// must not claim absence before it has looked.
    @Published private(set) var state: TorrentPropertiesState = .loading

    /// The torrent this model watches (the window's target id).
    let torrentID: TorrentID

    /// The torrent-lookup seam: the engine-side handle for `id`, or nil
    /// when the session does not know it (or is not up). Production wires
    /// this to `AppSessionHolder.torrent(id:)`; unit tests inject a
    /// closure over a fake engine — the model never names the engine,
    /// let alone the bridge.
    private let lookup: @MainActor (TorrentID) async -> (any Torrent)?

    init(
        torrentID: TorrentID,
        lookup: @escaping @MainActor (TorrentID) async -> (any Torrent)?
    ) {
        self.torrentID = torrentID
        self.lookup = lookup
    }

    /// One refresh pass — the whole contract lives in the file header:
    ///  - lookup nil -> `.absent` (keeps polling; self-healing);
    ///  - status() throws while the torrent IS present -> keep the last
    ///    observation (never `.absent`, never a wiped snapshot);
    ///  - files()/pieceStatus()/pieceAvailability() throwing -> nil for
    ///    that section only;
    ///  - success -> `.available` with the whole snapshot.
    func refresh() async {
        guard let torrent = await lookup(torrentID) else {
            state = .absent
            return
        }
        // A status throw here means "the torrent vanished from under this
        // pass" or a transient query failure — both keep the last
        // observation (TorrentListViewModel.refreshStatuses' pattern). The
        // NEXT pass decides absence via the lookup (or re-reads cleanly).
        guard let status = try? await torrent.status() else { return }
        // The per-torrent queries fail independently (the no-metadata case
        // throws ALL; the view branches on hasMetadata to tell "not yet"
        // from "failed").
        let files = try? await torrent.files()
        let pieces = try? await torrent.pieceStatus()
        let availability = try? await torrent.pieceAvailability()
        state = .available(TorrentPropertiesSnapshot(
            status: status, files: files, pieces: pieces,
            availability: availability))
    }
}