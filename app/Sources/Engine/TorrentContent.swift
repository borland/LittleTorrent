// LittleTorrent — engine boundary: per-torrent content, peers, trackers.
//
// Piece 2b. Pure Swift only: no bridge/Obj-C imports, no engine-implementation
// concepts. Foundation is limited to portable types (Data, URL, Date).

// MARK: - Files

/// One file within a torrent.
struct TorrentFile: Sendable, Hashable {
    /// File index within the torrent (stable for the torrent's lifetime).
    var index: Int
    /// File name, including any relative path within the torrent. This is the
    /// file's CURRENT name — while the engine's ".part" partial-file naming
    /// (Enhancement, 2026-12-27) holds an incomplete file, the name carries
    /// the ".part" suffix that is actually on disk; it reverts to the
    /// .torrent's canonical name at completion.
    var name: String
    /// File size in bytes.
    var size: Int64
    /// Fraction of this file's data present, 0.0 ... 1.0.
    var progress: Double
}

/// Download priority of a single file. Selection is expressed as a priority:
/// `.notDownloaded` files are excluded from `wantedSize` and never fetched.
enum FilePriority: Sendable, Hashable {
    /// Do not download this file (excluded from `wantedSize`).
    case notDownloaded
    /// Download this file at normal priority.
    case normal
}

// MARK: - Pieces

/// Piece-level status for a torrent with metadata.
struct TorrentPieceStatus: Sendable, Hashable {
    /// Total number of pieces.
    var pieceCount: Int
    /// Size of each piece in bytes (the last piece may be smaller).
    var pieceLength: Int
    /// Per-piece presence bitmap, indexed by piece index: `true` when the
    /// piece is fully present locally (downloaded or checked), `false`
    /// otherwise. Length equals `pieceCount`; empty when metadata is absent.
    var havePieces: [Bool]

    /// Number of pieces currently present.
    var piecesPresent: Int { havePieces.count(where: { $0 }) }
}

// MARK: - Peers

/// One peer connected (or candidate) for a torrent.
struct TorrentPeer: Sendable, Hashable {
    /// Peer address, as a host or `host:port` string.
    var address: String
    /// Client identification string reported by the peer (may be empty).
    var client: String
    /// Connection flags describing the peer, as an engine-reported string
    /// (e.g. encryption/remote-connection indicators). Empty when unknown.
    var flags: String
    /// Fraction of the wanted data this peer has, 0.0 ... 1.0.
    var progress: Double
    /// Speed at which we are downloading from this peer, bytes/second.
    var downloadRate: Int
    /// Speed at which we are uploading to this peer, bytes/second.
    var uploadRate: Int
}

// MARK: - Trackers

/// One tracker announce entry for a torrent.
struct TorrentTracker: Sendable, Hashable {
    /// Tracker announce URL.
    var announceURL: String
    /// Tracker tier — lower tiers are announced first.
    var tier: Int
    /// Current tracker state/message as reported by the engine (e.g. working,
    /// announcing, or a failure message). Empty when not yet known.
    var state: String
}