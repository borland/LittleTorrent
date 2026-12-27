// LittleTorrent — app layer: scripting command executor.
//
// Boundary rule: this directory never names a bridge type — only
// EngineLibtorrent touches the bridge. The executor talks to
// TorrentListViewModel exclusively (which depends only on the
// TorrentEngine protocol), so every command inherits the view model's
// guarantees:
//  - stop(id) is the view model's app-level Stop (save resume data,
//    then remove the torrent). The executor calls vm.stop(id) and must
//    never reimplement or "simplify" that ordering — the blob-before-
//    removal order is what keeps progress, and the refuse-on-save-
//    failure rule is what keeps a failed stop from losing data.
//  - start/stop with an unknown id throw TorrentListError.unknownTorrent
//    from the view model's guard, before any engine op — deterministic,
//    no network involved.
//
// `ScriptingCommands` is a thin async executor over a constructor-injected
// view model, split out so the AE handlers can call it headlessly in
// tests. It adds nothing beyond file reading and presentation mapping;
// every state mutation goes through the view model, never the engine.
//
// `list` returns value-type records carrying the same presentation values
// the UI shows (display name, progress text, state label, enabled flags),
// so Apple-event output is human-readable and matches the UI.

import Foundation

// MARK: - Command surface

/// The scripting commands LittleTorrent answers. `quit` is deliberately
/// absent: it's the standard suite, handled by NSApplication itself — no
/// custom handler, no teardown logic here.
enum ScriptingCommand: Equatable {
    case list
    case count
    case addTorrentFile(path: String)
    case addMagnet(link: String)
    case start(id: TorrentID)
    /// `stop <id>` — the view model's app-level Stop (save resume data,
    /// then remove). Pause has no AE command of its own.
    case stop(id: TorrentID)
    /// `remove <id>` — remove, files stay in place.
    case remove(id: TorrentID)
    /// `remove and delete files <id>` — deletion semantics (unconditional
    /// over the layout paths, async on the disk thread) live in the
    /// engine; this only passes the flag.
    case removeAndDeleteFiles(id: TorrentID)
}

// MARK: - List record

/// One entry of the `list` result: the row's presentation values, never
/// raw facts. Value type so the AE handler can encode a reply afterwards
/// without touching main-actor state.
///
/// `stateLabel` is nil until a refresh has observed a state — a fresh
/// row has no status facts yet.
struct ScriptingTorrentRecord: Equatable {
    /// Engine-owned torrent id (the info-hash as lowercase hex).
    let id: TorrentID
    let displayName: String
    let progressText: String
    let stateLabel: String?
    /// Start availability — false while the state is nil ("not enabled
    /// yet", NOT "paused").
    let startEnabled: Bool
    let stopEnabled: Bool

    /// Single mapping point — the AE output can't drift from the UI.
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

/// Errors from the scripting layer itself. Never names an engine-impl
/// type; anything the view model or engine throws propagates untouched.
enum ScriptingError: Error {
    /// Path missing, a directory, or otherwise not a readable file.
    case fileNotFound(path: String)
    /// Path exists but the contents couldn't be read (permissions, I/O).
    case fileReadFailed(path: String)
}

// MARK: - Executor

/// Executes the scripting commands against a constructor-injected
/// torrent-list view model: reads map rows into presentation records,
/// mutations call the matching view-model method and nothing else (the
/// view model owns the stop ordering, the unknown-id guards, and the row
/// bookkeeping).
///
/// Not main-actor isolated: callers on any context await across the
/// boundary. The AE handler bridges by pumping the main run loop — never
/// DispatchSemaphore (a semaphore-parked main thread can't service
/// main-actor delivery).
struct ScriptingCommands {
    private let viewModel: TorrentListViewModel

    init(viewModel: TorrentListViewModel) {
        self.viewModel = viewModel
    }

    // MARK: Read commands

    func list() async -> [ScriptingTorrentRecord] {
        let rows = await viewModel.rows
        return rows.map { ScriptingTorrentRecord(row: $0) }
    }

    func count() async -> Int {
        await viewModel.rows.count
    }

    // MARK: Add commands

    /// Reads the file and adds it through the view model.
    ///
    /// - Throws: `ScriptingError.fileNotFound` / `ScriptingError.
    ///   fileReadFailed` for a bad path; otherwise whatever the view
    ///   model throws for invalid torrent content — in which case no row
    ///   is created (the row is appended only after the engine accepts).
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
            throw ScriptingError.fileReadFailed(path: path)
        }
        return try await viewModel.add(torrentData: data)
    }

    /// Adds through the view model. The row exists immediately — the
    /// magnet's `dn=` supplies the display name without any network.
    @discardableResult
    func addMagnet(link: String) async throws -> TorrentID {
        try await viewModel.addMagnet(link: link)
    }

    // MARK: Mutation commands

    /// `start <id>` — resume, via the view model (its guard throws
    /// unknownTorrent before any engine op). On a stopped row this is the
    /// re-add path: the view model re-adds from the library record with
    /// the saved resume blob.
    func start(id: TorrentID) async throws {
        try await viewModel.start(id: id)
    }

    /// `stop <id>` — the view model's app-level Stop (save resume data,
    /// then remove). Do not reimplement: the blob-before-removal ordering
    /// is what keeps progress, and the refuse-on-save-failure rule keeps
    /// a failed stop from losing data.
    func stop(id: TorrentID) async throws {
        try await viewModel.stop(id: id)
    }

    func remove(id: TorrentID) async throws {
        try await viewModel.remove(id: id, deleteFiles: false)
    }

    /// Deletion semantics live in the engine; this only passes the flag.
    func removeAndDeleteFiles(id: TorrentID) async throws {
        try await viewModel.remove(id: id, deleteFiles: true)
    }
}