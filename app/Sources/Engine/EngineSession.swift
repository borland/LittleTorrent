// LittleTorrent — engine boundary: session-level value types.
//
// Pure Swift only: no bridge/Obj-C imports, no engine-implementation
// concepts. Foundation is limited to portable types (Data, URL, Date).

import Foundation

// MARK: - Torrent identity

/// Engine-owned torrent identity: the info-hash as a **lowercase-hex string**
/// (40 characters for v1 torrents). Deliberately a plain string alias rather
/// than an opaque handle — implementations must be able to hand these across
/// the bridge as annotated `NSString`s without wrapper types.
typealias TorrentID = String

// MARK: - Engine identity & capabilities

/// Static facts about the engine behind the protocol.
struct EngineInfo: Sendable, Hashable {
    /// Stable identifier for the engine implementation (e.g. `"littorrent-engine"`).
    var engineID: String
    /// Human-readable engine version string (e.g. `"2.1.3.0"`).
    var versionString: String
}

/// Feature flags the engine can honestly report at runtime — the UI should
/// consult these rather than assuming (capabilities differ across engine
/// implementations). Crypto-backend identity is deliberately NOT part of
/// this set: the UI only ever sees feature flags, never which backend
/// provides them.
struct EngineCapabilities: OptionSet, Sendable, Hashable {
    let rawValue: Int

    /// Distributed hash table for peer/magnet discovery.
    static let dht = EngineCapabilities(rawValue: 1 << 0)
    /// Peer-protocol encryption / encrypted peers (MSE/PE).
    static let peerEncryptionMSEPE = EngineCapabilities(rawValue: 1 << 1)
    /// Announcing to `https://` trackers. Engines whose TLS support is
    /// limited or absent simply do not set this flag.
    static let httpsTrackers = EngineCapabilities(rawValue: 1 << 2)
}

// MARK: - Session settings

/// Settings used to start an engine session. The engine auto-persists
/// session state in `resumeDirectory`: loaded on `start(settings:)`, saved
/// on `stop()`; the UI can force a write via `saveSessionState()`.
struct SessionSettings: Sendable {
    /// Default directory torrents are saved into when added without an
    /// explicit per-torrent save path.
    var savePath: URL
    /// Whether the distributed hash table is enabled for this session.
    var dhtEnabled: Bool = true
    /// Directory the engine persists per-torrent resume blobs and session
    /// state into. Created by the engine if it does not exist.
    var resumeDirectory: URL
    /// Port to listen on for incoming peers. `nil` lets the engine choose
    /// an ephemeral port.
    var listenPort: Int?
    /// Maximum number of torrents downloading simultaneously; `nil` =
    /// unlimited, mapped to libtorrent's documented -1 sentinel (NOT its
    /// default). The app's own default (3) comes from the preferences layer.
    var maxActiveDownloads: Int?
    /// Maximum number of torrents seeding simultaneously; `nil` =
    /// unlimited (same -1 sentinel semantics).
    var maxActiveSeeds: Int?
    /// Maximum number of torrents active (not paused) overall — libtorrent's
    /// `active_limit` hard cap over the downloading and seeding limits
    /// together; `nil` = unlimited via the -1 sentinel. Passing -1 is what
    /// makes an unlimited `maxActiveSeeds` honest: libtorrent's own default
    /// (500) would silently bound "unlimited" seeding at 500.
    var maxActiveTorrents: Int?

    init(
        savePath: URL,
        dhtEnabled: Bool = true,
        resumeDirectory: URL,
        listenPort: Int? = nil,
        maxActiveDownloads: Int? = nil,
        maxActiveSeeds: Int? = nil,
        maxActiveTorrents: Int? = nil
    ) {
        self.savePath = savePath
        self.dhtEnabled = dhtEnabled
        self.resumeDirectory = resumeDirectory
        self.listenPort = listenPort
        self.maxActiveDownloads = maxActiveDownloads
        self.maxActiveSeeds = maxActiveSeeds
        self.maxActiveTorrents = maxActiveTorrents
    }
}

// MARK: - Queue limits

/// Session-scope queue-management limits: how many auto-managed torrents of
/// each kind (downloading / seeding) may be active at once. Authorized
/// frozen-surface addition so the settings screen can change them live.
///
/// UNLIMITED is `nil`, mapped to libtorrent's documented -1 sentinel (any
/// negative reads as unlimited) — real semantics, not a clamped
/// approximation.
///
/// SCOPE: limits govern AUTO-MANAGED torrents only. Hard-paused or stopped
/// torrents sit outside the queue manager's lists and never count; a QUEUED
/// torrent stays a list member and keeps its slot claim.
///
/// ADD-TIMING QUIRK: libtorrent's add-time early re-queue heuristic reads
/// the RAW settings values, so with BOTH limits unlimited the early trigger
/// is skipped. Harmless: with both unlimited there is nothing to pause. The
/// 30 s `auto_manage_interval` tick and the end-of-check recalculation
/// backstop it.
struct QueueLimits: Sendable, Equatable, Codable {
    /// Maximum simultaneously downloading torrents; `nil` = unlimited.
    var maxActiveDownloads: Int?
    /// Maximum simultaneously seeding torrents; `nil` = unlimited.
    var maxActiveSeeds: Int?

    init(maxActiveDownloads: Int? = nil, maxActiveSeeds: Int? = nil) {
        self.maxActiveDownloads = maxActiveDownloads
        self.maxActiveSeeds = maxActiveSeeds
    }
}

// MARK: - Add options

/// Per-add options for `TorrentEngine.addTorrent(data:options:)` and
/// `TorrentEngine.addMagnet(link:options:)`.
struct TorrentAddOptions: Sendable {
    /// Directory this torrent's files are saved into.
    var savePath: URL
    /// Start the torrent paused (no network activity) instead of immediately.
    var paused: Bool = false
    /// Per-torrent download speed limit in bytes/second applied at add time;
    /// `nil` = unlimited.
    var downloadLimit: Int?
    /// Per-torrent upload speed limit in bytes/second applied at add time;
    /// `nil` = unlimited.
    var uploadLimit: Int?
    /// Fastresume blob previously obtained from `Torrent.saveResumeData()`.
    /// When supplied alongside metadata, the engine restores progress/state
    /// without re-checking from scratch. `nil` = no resume data.
    var resumeData: Data?

    init(
        savePath: URL,
        paused: Bool = false,
        downloadLimit: Int? = nil,
        uploadLimit: Int? = nil,
        resumeData: Data? = nil
    ) {
        self.savePath = savePath
        self.paused = paused
        self.downloadLimit = downloadLimit
        self.uploadLimit = uploadLimit
        self.resumeData = resumeData
    }
}