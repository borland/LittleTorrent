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

import Combine
import Foundation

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

    /// The engine — consumed strictly through the protocol.
    private let engine: any TorrentEngine
    /// Directory torrents are saved into, passed as `TorrentAddOptions.savePath`.
    private let savePath: URL

    init(engine: any TorrentEngine, savePath: URL) {
        self.engine = engine
        self.savePath = savePath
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
    /// - Returns: the engine-owned `TorrentID` of the added torrent.
    /// - Throws: if the data is invalid or the add fails — in that case NO
    ///   row is created (the row is appended only after the engine accepts).
    @discardableResult
    func add(torrentData: Data) async throws -> TorrentID {
        let id = try await engine.addTorrent(
            data: torrentData, options: TorrentAddOptions(savePath: savePath))
        appendRow(id: id)
        return id
    }

    /// Adds a magnet link. The row exists immediately with an empty name —
    /// `TorrentStatus.name` is `""` until metadata arrives, which may never
    /// happen without peers.
    ///
    /// - Returns: the engine-owned `TorrentID` (the magnet's info-hash).
    /// - Throws: if the link is invalid or the add fails — NO row is created.
    @discardableResult
    func addMagnet(link: String) async throws -> TorrentID {
        let id = try await engine.addMagnet(
            link: link, options: TorrentAddOptions(savePath: savePath))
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
    }
}