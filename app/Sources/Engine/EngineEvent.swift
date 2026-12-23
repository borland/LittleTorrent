// LittleTorrent — engine boundary: event delivery.
//
// Piece 2b. Pure Swift only: no bridge/Obj-C imports, no engine-implementation
// concepts. Foundation is limited to portable types (Data, URL, Date).

// MARK: - Delivery mechanism (fixed by piece 2b — do not vary later)
//
// Events are delivered via a **plain handler closure** (`EngineEventHandler`),
// NOT an `AsyncStream`. This was chosen under the latitude granted by
// decision 2a-Q3 ("whether events are delivered via plain handler closures or
// an AsyncStream wrapper is an implementation detail — the executor picks one
// in 2b, records the choice, and must not vary it across later pieces").
//
// Threading contract (decision 2a-Q3): the handler is invoked on the main
// actor. Implementations funnel all engine-internal work through one serial
// queue and hop event delivery to `@MainActor` before calling the handler.
// Progress is NOT evented — the UI polls `Torrent.status()`.

/// Handler invoked on the main actor for each engine event.
typealias EngineEventHandler = @MainActor (EngineEvent) -> Void

// MARK: - Events

/// Events the engine emits to the registered `EngineEventHandler`.
///
/// This set is the contract for the alert plumbing (piece 2f) and resume
/// failure surfacing (piece 2j); it is deliberately small. Progress and
/// status changes short of a state transition are polled, not evented.
enum EngineEvent: Sendable, Hashable {
    /// A torrent was added to the session (after both file-add and
    /// magnet-add; the id is the torrent's info-hash id).
    case torrentAdded(id: TorrentID)
    /// Metadata (name, file list, pieces) was fetched for a torrent —
    /// fires for magnets that started metadata-less.
    case metadataReceived(id: TorrentID)
    /// The engine finished hash-checking a torrent's data.
    case hashChecked(id: TorrentID)
    /// A torrent's lifecycle state changed (see `TorrentState`).
    case stateChanged(id: TorrentID, state: TorrentState)
    /// A torrent finished: all wanted data is present and it entered seeding.
    case torrentFinished(id: TorrentID)
    /// Resume data was successfully generated and persisted for a torrent.
    case resumeDataSaved(id: TorrentID)
    /// Resume data generation failed for a torrent; carries a human-readable
    /// reason.
    case resumeDataFailed(id: TorrentID, message: String)
    /// A diagnostic log line from the engine (session-level, not
    /// torrent-specific).
    case sessionLog(message: String)
}