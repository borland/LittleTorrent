// LittleTorrent — engine boundary: the TorrentEngine + Torrent protocols.
//
// Piece 2b. This is the stable boundary between the UI and any torrent
// engine implementation: pure Swift only — no bridge/Obj-C imports, no
// engine-implementation concepts, no libtorrent names. Foundation is limited
// to portable types (Data, URL, Date). The protocol surface is frozen at
// piece 2b's commit; later additions are orchestrator-approved boundary
// changes. The user-authorized additions against this freeze are:
//  - `Torrent.pieceAvailability()` (2026-12-26 "Availability grid redux",
//    decisions.md) — its doc comment carries the shape rationale.
//  - `TorrentEngine.setQueueLimits(_:)` / `queueLimits()` (2026-12-27
//    "Queue management and limiting" — the user's requirement text
//    explicitly includes "You can modify the engine API surface"); their
//    doc comments carry the rationale.
//
// Threading contract (decision 2a-Q3): the whole public API is `async`.
// Implementations own all engine-internal access on one serial queue and hop
// results back to the caller; events reach `EngineEventHandler` on the main
// actor (see EngineEvent.swift). Callers never need to lock.

import Foundation

// MARK: - Engine (session scope)

/// A torrent engine session: lifecycle, settings, capabilities, adding and
/// removing torrents, global speed limits, and session-state persistence.
///
/// Per-torrent operations live on the `Torrent` protocol, obtained from a
/// running session via `torrent(id:)` / `torrents()`.
protocol TorrentEngine: Sendable {
    // MARK: Identity & capabilities

    /// Static identity of this engine implementation.
    var engineInfo: EngineInfo { get }

    /// Feature flags this engine honestly supports (DHT, peer encryption,
    /// HTTPS trackers, ...). The UI must consult this instead of assuming.
    var capabilities: EngineCapabilities { get }

    // MARK: Lifecycle

    /// Start the session with the given settings. Loads persisted session
    /// state from `settings.resumeDirectory` when present.
    ///
    /// - Throws: if the session cannot be started (e.g. unusable paths).
    func start(settings: SessionSettings) async throws

    /// Stop the session. Persists session state to the resume directory
    /// before returning; torrents are not removed.
    func stop() async

    // MARK: Events

    /// Register (or clear, with `nil`) the handler for engine events.
    /// The handler is invoked on the main actor. Replaces any previously
    /// registered handler. Progress is not evented — poll `Torrent.status()`.
    func setEventHandler(_ handler: EngineEventHandler?) async

    // MARK: Adding & removing

    /// Add a torrent from the contents of a `.torrent` file.
    ///
    /// - Returns: the engine-owned `TorrentID` (lowercase-hex info-hash
    ///   string) for the added torrent.
    /// - Throws: if the data is not a valid torrent or the add fails.
    func addTorrent(data: Data, options: TorrentAddOptions) async throws -> TorrentID

    /// Add a torrent from a magnet link. Metadata arrives asynchronously —
    /// watch for `EngineEvent.metadataReceived`, or poll
    /// `TorrentStatus.hasMetadata`.
    ///
    /// - Returns: the engine-owned `TorrentID` (the magnet's info-hash).
    /// - Throws: if the link is not a valid magnet URI or the add fails.
    func addMagnet(link: String, options: TorrentAddOptions) async throws -> TorrentID

    /// Remove a torrent from the session.
    /// - Parameters:
    ///   - id: the torrent's `TorrentID`.
    ///   - deleteFiles: when `true`, also delete the torrent's files from
    ///     disk; when `false`, leave the data in place.
    /// - Throws: if `id` is unknown or removal fails.
    func removeTorrent(id: TorrentID, deleteFiles: Bool) async throws

    // MARK: Torrent access

    /// All torrents currently in the session, by id.
    func torrents() async -> [TorrentID: any Torrent]

    /// The torrent with the given id, or `nil` if unknown.
    func torrent(id: TorrentID) async -> (any Torrent)?

    // MARK: Global speed limits

    /// Set the session-wide download speed limit in bytes/second; `nil`
    /// removes the limit.
    func setGlobalDownloadLimit(bytesPerSecond: Int?) async

    /// Set the session-wide upload speed limit in bytes/second; `nil`
    /// removes the limit.
    func setGlobalUploadLimit(bytesPerSecond: Int?) async

    /// Current session-wide download limit in bytes/second, or `nil` when
    /// unlimited.
    func globalDownloadLimit() async -> Int?

    /// Current session-wide upload limit in bytes/second, or `nil` when
    /// unlimited.
    func globalUploadLimit() async -> Int?

    // MARK: Queue management

    /// Sets the session's queue-management limits (see `QueueLimits`).
    ///
    /// 🔴 BOUNDARY ADDITION (authorized, 2026-12-27 "Queue management and
    /// limiting"): the frozen surface expresses the limits ONLY at session
    /// construction (`SessionSettings.maxActiveDownloads/maxActiveSeeds`);
    /// the settings screen needs to change them on a RUNNING session, which
    /// nothing in the frozen surface can express. Shape follows the
    /// global-speed-limit members just above (a `nil` = unlimited value
    /// type in, applied to the session).
    ///
    /// APPLIES LIVE: libtorrent registers a re-queue callback for both
    /// limits (settings_pack.cpp @ 87b77c0:270-271 — the apply handler
    /// `trigger_auto_manage`), so applying a pack post-start re-runs the
    /// queue manager immediately; no restart is needed. The application is
    /// asynchronous inside the engine (the same class of caveat as
    /// `setGlobalDownloadLimit`): readers must POLL `queueLimits()` — and
    /// any observed queue effect — rather than assume it landed on return.
    ///
    /// Non-throwing by the same precedent as the global-limit setters: a
    /// failure (no running session) is reported on stderr, and the caller
    /// can verify with `queueLimits()`.
    func setQueueLimits(_ limits: QueueLimits) async

    /// The session's current queue-management limits; a `nil` member means
    /// unlimited.
    ///
    /// Reads the engine's live settings back (libtorrent's `get_settings()`
    /// is a synchronous read of the applied pack), so this is the honest
    /// verification path after `setQueueLimits` — poll it, don't assume
    /// (the setter's write is asynchronous inside the engine). With no
    /// running session the answer is the identity value (both `nil` =
    /// unlimited — the same "no fact yet" shape `globalDownloadLimit()`
    /// uses with its `nil`).
    func queueLimits() async -> QueueLimits

    // MARK: Session-state persistence

    /// Force an immediate write of session state (queue positions, DHT node
    /// cache, ...) into the session's resume directory.
    ///
    /// The engine additionally persists this automatically: session state is
    /// saved on `stop()` and per-torrent resume blobs are written as they
    /// complete. This method exists for explicit "save now" requests (e.g.
    /// before quit).
    ///
    /// - Throws: if the state cannot be written.
    func saveSessionState() async throws
}

// MARK: - Torrent (per-torrent scope)

/// A single torrent within a session: status, files, pieces, peers,
/// trackers, speed limits, queueing, and resume data.
///
/// Obtained from a running `TorrentEngine`; identity is the engine-owned
/// `TorrentID`, never an implementation handle.
protocol Torrent: Sendable {
    /// This torrent's engine-owned id (lowercase-hex info-hash string).
    var id: TorrentID { get }

    // MARK: Status

    /// Current status snapshot. Progress is polled through this, not evented.
    /// - Throws: if the torrent was removed or the query fails.
    func status() async throws -> TorrentStatus

    // MARK: Files, priorities & selection

    /// All files in the torrent. Empty until metadata is available.
    /// - Throws: if the query fails.
    func files() async throws -> [TorrentFile]

    /// Current download priority of every file, indexed by file index
    /// (parallel to `files()`).
    /// - Throws: if the torrent has no metadata or the query fails.
    func filePriorities() async throws -> [FilePriority]

    /// Enable or disable downloading for the given file indices. Deselected
    /// files are excluded from `wantedSize` and have their data removed if
    /// already present.
    /// - Throws: if an index is out of range or the operation fails.
    func setFileSelection(indices: [Int], enabled: Bool) async throws

    // MARK: Pieces

    /// Piece count, piece length, and the per-piece presence bitmap.
    /// - Throws: if the torrent has no metadata or the query fails.
    func pieceStatus() async throws -> TorrentPieceStatus

    /// Per-piece swarm availability, indexed by piece index (parallel to
    /// `pieceStatus()`'s bitmap): each entry is the number of peers the
    /// engine knows to have that piece — a COUNT, never a fraction, so
    /// entries run from 0 (no known peer has the piece) upward.
    ///
    /// A bare `[Int]` rather than a wrapper struct: the piece count and
    /// piece length are already carried by `pieceStatus()`, and duplicating
    /// them here would create a second source of truth — when non-empty,
    /// the array's own length IS the piece count. Portable Foundation shape
    /// (a plain integer array), no engine specifics.
    ///
    /// An EMPTY result is the honest "not tracked" answer: engines may stop
    /// tracking availability once the torrent itself is complete (and never
    /// track it before metadata exists — that case throws, like
    /// `pieceStatus()`).
    ///
    /// Boundary note: this member is the ONE addition the user authorized
    /// against the 2b freeze on 2026-12-26 ("Availability grid redux",
    /// decisions.md) — exemption for this feature only; the standing shape
    /// constraints (portable types, no engine-specific details) still apply.
    ///
    /// - Throws: if the torrent has no metadata or the query fails.
    func pieceAvailability() async throws -> [Int]

    // MARK: Peers & trackers

    /// Peers currently connected (or candidates) for this torrent. May
    /// legitimately be empty — especially for magnets awaiting metadata.
    /// - Throws: if the query fails.
    func peers() async throws -> [TorrentPeer]

    /// Tracker announce entries for this torrent. Empty for magnets until
    /// metadata arrives.
    /// - Throws: if the query fails.
    func trackers() async throws -> [TorrentTracker]

    // MARK: Speed limits

    /// Per-torrent download limit in bytes/second; `nil` removes the limit.
    /// - Throws: if the operation fails.
    func setDownloadLimit(bytesPerSecond: Int?) async throws

    /// Per-torrent upload limit in bytes/second; `nil` removes the limit.
    /// - Throws: if the operation fails.
    func setUploadLimit(bytesPerSecond: Int?) async throws

    /// Current per-torrent download limit in bytes/second, or `nil` when
    /// unlimited.
    func downloadLimit() async throws -> Int?

    /// Current per-torrent upload limit in bytes/second, or `nil` when
    /// unlimited.
    func uploadLimit() async throws -> Int?

    // MARK: Queueing

    /// Pause this torrent (no network activity).
    /// - Throws: if the operation fails.
    func pause() async throws

    /// Resume this torrent after a pause.
    /// - Throws: if the operation fails.
    func resume() async throws

    /// Move this torrent's queue position by the given direction. No-op
    /// when the engine is not queue-limiting.
    /// - Throws: if the operation fails.
    func moveQueuePosition(_ direction: QueueDirection) async throws

    /// Set this torrent's absolute queue position (0 = first). No-op when
    /// the engine is not queue-limiting.
    /// - Throws: if the position is invalid or the operation fails.
    func setQueuePosition(_ position: Int) async throws

    /// Toggle whether the engine manages this torrent's queue position
    /// automatically. When enabled, the engine may move the torrent
    /// regardless of explicit position requests.
    /// - Throws: if the operation fails.
    func setAutoManage(_ enabled: Bool) async throws

    // MARK: Fastresume

    /// Request fresh resume data for this torrent. The completion delivers
    /// the blob, suitable for passing back as `TorrentAddOptions.resumeData`
    /// on a re-add.
    ///
    /// The engine additionally persists resume blobs automatically as they
    /// complete (see `SessionSettings.resumeDirectory`); this method exists
    /// for callers that need the blob explicitly.
    ///
    /// - Throws: if resume data cannot be generated (the engine also reports
    ///   failure via `EngineEvent.resumeDataFailed`).
    func saveResumeData() async throws -> Data
}

// MARK: - Queue directions

/// Direction for `Torrent.moveQueuePosition(_:)`.
enum QueueDirection: Sendable, Hashable {
    case up
    case down
    case top
    case bottom
}