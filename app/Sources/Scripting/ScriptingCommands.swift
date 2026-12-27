// LittleTorrent — app layer: scripting command executor (piece 4a, step 4).
//
// Boundary discipline (breakdown-4 Q1(a)/D1): this lives in
// app/Sources/Scripting/ and must NEVER name any bridge type — only
// EngineLibtorrent/ touches the bridge (the boundary audit greps this
// directory for bridge names and must come back empty, comments included).
// The executor talks to TorrentListViewModel exclusively (which itself
// depends only on the TorrentEngine protocol), so the whole scripting
// surface inherits the view model's guarantees:
//  - stop(id) is the view model's app-level Stop (saveResumeData THEN
//    removeTorrent — the 2026-12-27 pause/stop fix; the old D1 sequence,
//    setAutoManage(false) THEN pause, is now vm.pause). The executor calls
//    vm.stop(id); it inherits the ordering and must never reimplement or
//    "simplify" it.
//  - start/stop with an unknown id throw TorrentListError.unknownTorrent
//    from the view model's guard, BEFORE any engine op — deterministic and
//    network-independent (B1).
//
// Design (breakdown-4 D2/D6):
//  - `ScriptingCommand` is the command surface, mirroring step 3 exactly:
//    list, count, add torrent file, add magnet, start, stop, remove,
//    remove-and-delete-files. (`quit` is the standard suite — no custom
//    handler, no teardown logic; step 6.)
//  - `ScriptingCommands` is a THIN async executor over a
//    constructor-injected view model: the same logic the 4b AE handlers
//    will call, split out now so it is headlessly testable (D6). It adds
//    nothing beyond file reading and presentation mapping — every state
//    mutation goes through the view model, never the engine directly.
//  - `list` returns VALUE-TYPE records carrying the PRESENTATION values
//    (displayName, progressText, stateLabel, startEnabled/stopEnabled —
//    B2), not raw facts: that is what makes Apple-event output
//    human-readable and makes the AE view match the UI.
//  - `add torrent file <path>` reads the file's Data via FileManager
//    (app-layer, fine) and throws a SCRIPTING-layer error on a missing or
//    unreadable path. The error type never names an engine-implementation
//    type (same discipline as TorrentListError); an INVALID torrent's
//    content error propagates from the view model untouched — the
//    executor does not name or wrap it.

import Foundation

// MARK: - Command surface (decision D2)

/// The scripting commands LittleTorrent answers, mirroring step 3's
/// verified surface exactly (D2). The 4b AE handlers decode Apple event
/// descriptors into these cases and call the matching executor method.
/// `quit` is deliberately absent: it is the standard suite, handled by
/// NSApplication natively (A3), with no custom handler and no teardown
/// logic here (that is step 6).
enum ScriptingCommand: Equatable {
    /// `list torrents` — every row, in add order, as presentation records.
    case list
    /// `count torrents` — the number of rows.
    case count
    /// `add torrent file <path>` — add from a `.torrent` file on disk.
    case addTorrentFile(path: String)
    /// `add magnet <link>` — add from a magnet link.
    case addMagnet(link: String)
    /// `start <id>` — resume a torrent.
    case start(id: TorrentID)
    /// `stop <id>` — stop a torrent. Since the 2026-12-27 pause/stop fix
    /// this routes to the view model's app-level Stop (saveResumeData +
    /// removeTorrent — the torrent leaves the engine's view, the row shows
    /// `.stopped`; the old D1 sequence, setAutoManage(false) + pause, is
    /// now the PAUSE action and has no AE command of its own).
    case stop(id: TorrentID)
    /// `remove <id>` — remove a torrent, leaving its files in place.
    case remove(id: TorrentID)
    /// `remove and delete files <id>` — remove and delete its files (D4:
    /// unconditional over the torrent's layout paths, async on the disk
    /// thread — semantics live in the engine, this only passes the flag).
    case removeAndDeleteFiles(id: TorrentID)
}

// MARK: - List record

/// One entry of the `list` command's result: the row's PRESENTATION values
/// (B2), never raw facts. Value type so 4b can encode it into a reply
/// descriptor without touching main-actor state afterwards.
///
/// `stateLabel` is `nil` while no refresh has observed a state — the same
/// "not observed yet" fact the UI shows (a row created by a successful add
/// has no status facts until a refresh fills them in; B2).
struct ScriptingTorrentRecord: Equatable {
    /// Engine-owned torrent id (lowercase-hex info-hash string).
    let id: TorrentID
    /// Display name — the torrent name, or the metadata fallback while
    /// the name is empty (B2: `RowPresentation.displayName`).
    let displayName: String
    /// One-decimal percentage text, e.g. "0.0%" (B2).
    let progressText: String
    /// Human-readable state label, or nil while unobserved (B2).
    let stateLabel: String?
    /// Whether Start is available for this row (B2: false while state is
    /// nil — "not enabled yet", NOT "paused").
    let startEnabled: Bool
    /// Whether Stop is available for this row (B2: the row's `stopEnabled`
    /// — every observed state except `.stopped` and nil; reshaped by the
    /// 2026-12-27 pause/stop fix, which made Stop the app-level removal
    /// and Pause the queue-management exit).
    let stopEnabled: Bool

    /// Builds the record from a view-model row's derived presentation
    /// fields — the single mapping point, so the AE output cannot drift
    /// from what the UI shows.
    init(row: TorrentRow) {
        id = row.id
        displayName = row.displayName
        progressText = row.progressText
        stateLabel = row.stateLabel
        startEnabled = row.startEnabled
        stopEnabled = row.stopEnabled
    }
}

// MARK: - Errors

/// Errors surfaced by the scripting layer itself. Like `TorrentListError`,
/// this never names an engine-implementation error type (boundary
/// discipline): the executor's OWN failures are typed here; anything the
/// view model or engine throws propagates to the caller untouched (the
/// caller — 4b's AE handler — renders it; the executor neither names nor
/// wraps it).
enum ScriptingError: Error {
    /// `add torrent file <path>`: the path is missing, is a directory, or
    /// is otherwise not a readable file at the given path.
    case fileNotFound(path: String)
    /// `add torrent file <path>`: the path exists but its contents could
    /// not be read (permissions, I/O error, ...).
    case fileReadFailed(path: String)
}

// MARK: - Executor

/// Executes the scripting commands against a constructor-injected
/// torrent-list view model.
///
/// A thin, stateless pass-through: read commands map the view model's
/// rows into presentation records; mutation commands call the matching
/// view-model method and nothing else (the view model owns the stop
/// ordering, the unknown-id guards, and the row bookkeeping). The
/// methods mirror the view model's async shape so 4b's handler bridging
/// (main-run-loop pumping, D3) has a plain async surface to await.
///
/// Not main-actor isolated: callers on any context await across the
/// boundary, exactly as the selftest driving Tasks do. (4b's synchronous
/// AE handler will bridge to these methods by pumping the main run loop —
/// never DispatchSemaphore; 2f.)
struct ScriptingCommands {
    private let viewModel: TorrentListViewModel

    init(viewModel: TorrentListViewModel) {
        self.viewModel = viewModel
    }

    // MARK: Read commands

    /// `list torrents` — the current rows as presentation records, in add
    /// order. Read-through, never cached (breakdown-4 cross-step note:
    /// step 5's save-location preference will be followed automatically).
    func list() async -> [ScriptingTorrentRecord] {
        let rows = await viewModel.rows
        return rows.map { ScriptingTorrentRecord(row: $0) }
    }

    /// `count torrents` — the number of rows.
    func count() async -> Int {
        await viewModel.rows.count
    }

    // MARK: Add commands

    /// `add torrent file <path>` — reads the file's contents and adds it
    /// through the view model.
    ///
    /// - Returns: the engine-owned `TorrentID` of the added torrent.
    /// - Throws: `ScriptingError.fileNotFound` / `ScriptingError.
    ///   fileReadFailed` for a missing/unreadable path (the scripting
    ///   layer's own errors), or whatever the view model/engine throws for
    ///   invalid torrent content — in that case NO row is created (the
    ///   view model appends the row only after the engine accepts).
    @discardableResult
    func add(torrentFileAtPath path: String) async throws -> TorrentID {
        let url = URL(fileURLWithPath: path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path,
                                             isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw ScriptingError.fileNotFound(path: path)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            // The read failure is surfaced as the scripting layer's own
            // error; the underlying POSIX detail is not part of the
            // scripting surface (and must not name any engine type).
            throw ScriptingError.fileReadFailed(path: path)
        }
        return try await viewModel.add(torrentData: data)
    }

    /// `add magnet <link>` — adds through the view model. The row exists
    /// immediately; the magnet's `dn=` supplies the display name without
    /// any network (D3).
    ///
    /// - Returns: the engine-owned `TorrentID` (the magnet's info-hash).
    @discardableResult
    func addMagnet(link: String) async throws -> TorrentID {
        try await viewModel.addMagnet(link: link)
    }

    // MARK: Mutation commands

    /// `start <id>` — resume, via the view model (its guard throws
    /// `TorrentListError.unknownTorrent` before any engine op). On a
    /// STOPPED row this is the re-add path (2026-12-27 pause/stop fix):
    /// the view model re-adds from the library record with the saved
    /// resume blob.
    func start(id: TorrentID) async throws {
        try await viewModel.start(id: id)
    }

    /// `stop <id>` — stop, via the view model, INHERITING the app-level
    /// Stop ordering (saveResumeData THEN removeTorrent; TorrentListViewModel
    /// .stop, 2026-12-27 pause/stop fix — the old D1 sequence is now
    /// vm.pause). Do not reimplement here: the blob-before-removal ordering
    /// is what keeps progress, and the refuse-on-save-failure rule is what
    /// keeps a failed stop from losing data.
    func stop(id: TorrentID) async throws {
        try await viewModel.stop(id: id)
    }

    /// `remove <id>` — remove, files stay in place.
    func remove(id: TorrentID) async throws {
        try await viewModel.remove(id: id, deleteFiles: false)
    }

    /// `remove and delete files <id>` — remove with `deleteFiles: true`.
    /// The deletion semantics (unconditional over layout paths, async on
    /// the disk thread, D4) live in the engine; this only passes the flag
    /// through the view model.
    func removeAndDeleteFiles(id: TorrentID) async throws {
        try await viewModel.remove(id: id, deleteFiles: true)
    }
}