// LittleTorrent — engine boundary: torrent state & status snapshot.
//
// Piece 2b. Pure Swift only: no bridge/Obj-C imports, no engine-implementation
// concepts. Foundation is limited to portable types (Data, URL, Date).

import Foundation

// MARK: - State

/// High-level lifecycle state of a torrent, in UI terms.
///
/// Progress is deliberately **not** part of this enum — it lives in
/// `TorrentStatus.progress` and is polled via status, not evented.
///
/// `.stopped` is the ONE case the engine never reports (the 2026-12-27
/// pause/stop-semantics fix, user-authorized against this enum's freeze):
/// libtorrent has no stopped state — its states are flag-derived
/// (paused/queued read through `torrent_status.paused` +
/// `is_auto_managed`, the ABI-2 `state_t` set has no stopped member), so
/// Stopped is an APP-level fact: the app knows about a partially-
/// completed torrent that has been REMOVED FROM THE ENGINE'S VIEW (the
/// resume blob is saved first, files stay on disk). A row in `.stopped`
/// has no engine handle — its state comes from the app's own records,
/// not from status polling (TorrentListViewModel owns that derivation).
enum TorrentState: Sendable, Hashable {
    /// User-paused; no network activity. The app's Pause action lands
    /// here and STAYS here until the user acts (the torrent is out of
    /// the engine's queue manager's hands).
    case paused
    /// Removed from the engine's view while the app keeps the library
    /// record (Stop). No engine presence: no peers, no rates, no queue
    /// slot — files stay on disk, progress survives through the saved
    /// resume blob. NOT active (it touches neither network nor disk)
    /// and NOT queue-eligible. See the enum's doc for why the engine
    /// never reports this state.
    case stopped
    /// Verifying previously downloaded data against the hash check.
    case checking
    /// Verifying resume data before starting.
    case checkingResumeData
    /// Fetching metadata (magnet without a `.torrent` file yet).
    case fetchingMetadata
    /// Queued waiting for an active slot to free up.
    case queued
    /// Actively downloading file pieces.
    case downloading
    /// Metadata fully downloaded; all file pieces present, uploading as
    /// needed.
    case seeding
    /// Allocating/reserving disk space for the files.
    case allocating
    /// Moving files to a new save path.
    case moving

    /// Whether the torrent is in any state that touches the network or disk
    /// (i.e. neither held nor removed). `.stopped` is NOT active — a
    /// removed torrent does no work at all — and neither are `.paused`
    /// (held) or `.queued` (waiting for a slot).
    var isActive: Bool {
        switch self {
        case .paused, .queued, .stopped:
            return false
        case .checking, .checkingResumeData, .fetchingMetadata,
             .downloading, .seeding, .allocating, .moving:
            return true
        }
    }
}

// MARK: - Status snapshot

/// Point-in-time snapshot of a torrent's progress and health.
///
/// Snapshots are polled (via `Torrent.status()`), not pushed: the engine
/// does not emit progress events.
struct TorrentStatus: Sendable, Hashable {
    /// Torrent name, from metadata. Empty string while metadata has not
    /// been fetched yet.
    var name: String
    /// Fraction of the wanted data present, 0.0 ... 1.0.
    var progress: Double
    /// Current download speed in bytes/second.
    var downloadRate: Int
    /// Current upload speed in bytes/second.
    var uploadRate: Int
    /// Current lifecycle state.
    var state: TorrentState
    /// Total size of all files in bytes (0 until metadata is known).
    var totalSize: Int64
    /// Size of the files the user actually wants, in bytes — the denominator
    /// for `progress` when some files are deselected.
    var wantedSize: Int64
    /// Directory the torrent's files live in.
    var savePath: URL
    /// Number of peers currently connected.
    var peerCount: Int
    /// Number of connected peers that are seeds (have the complete torrent).
    var seedCount: Int
    /// Estimated seconds until download completes; `nil` when not
    /// meaningful (seeding, paused, no metadata, or rates too low to
    /// estimate).
    var etaSeconds: Double?
    /// Swarm availability — average number of complete copies of the torrent
    /// per peer. 0.0 when unknown.
    var availability: Double
    /// Position in the engine's queue (0 = first). Only meaningful when the
    /// engine is queue-limiting.
    var queuePosition: Int
    /// Whether the engine manages this torrent's queue position automatically.
    var autoManaged: Bool
    /// Whether full metadata (name, file list, pieces) has been fetched.
    /// `false` for magnets still fetching metadata.
    var hasMetadata: Bool
}