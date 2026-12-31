// LittleTorrent — engine boundary: event delivery.
//
// Pure Swift only: no bridge/Obj-C imports, no engine-implementation
// concepts. Foundation is limited to portable types (Data, URL, Date).

// MARK: - Delivery mechanism (fixed — do not vary later)
//
// Delivery is a plain handler closure, not an AsyncStream — a fixed
// decision; don't vary it later. The handler runs on the main actor.
// Progress is not evented — the UI polls `Torrent.status()`.

/// Handler invoked on the main actor for each engine event.
typealias EngineEventHandler = @MainActor (EngineEvent) -> Void

// MARK: - Events

/// Events the engine emits to the registered `EngineEventHandler`.
enum EngineEvent: Sendable, Hashable {
    /// A torrent was added to the session (file-add or magnet-add).
    case torrentAdded(id: TorrentID)
    /// Metadata (name, file list, pieces) was fetched — fires for magnets
    /// that started metadata-less.
    case metadataReceived(id: TorrentID)
    /// The engine finished hash-checking the torrent's data.
    case hashChecked(id: TorrentID)
    /// A torrent's lifecycle state changed (see `TorrentState`).
    case stateChanged(id: TorrentID, state: TorrentState)
    /// A torrent finished: all wanted data is present and it is seeding.
    case torrentFinished(id: TorrentID)
    /// Resume data was generated and persisted for a torrent.
    case resumeDataSaved(id: TorrentID)
    /// Resume data generation failed; `message` is human-readable.
    case resumeDataFailed(id: TorrentID, message: String)
    /// A session-level (not torrent-specific) diagnostic log line.
    case sessionLog(message: String)
}