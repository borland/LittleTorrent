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

/// Settings used to start an engine session.
///
/// The engine **auto-persists** session state (peer/DHT node cache, queue
/// positions, etc.) inside `resumeDirectory`: it loads state from that
/// directory on `start(settings:)` and saves it again on `stop()`. The UI
/// can also force an immediate write via `TorrentEngine.saveSessionState()`.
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
    /// UNLIMITED — the engine passes libtorrent's documented -1 sentinel
    /// through (settings_pack.hpp @ 87b77c0:1403, "Setting the value to -1
    /// means unlimited"), NOT libtorrent's default. The app's own default
    /// (3) arrives via the preferences layer (AppPreferences.queueLimits)
    /// before start.
    var maxActiveDownloads: Int?
    /// Maximum number of torrents seeding simultaneously; `nil` =
    /// UNLIMITED (same -1 sentinel semantics as `maxActiveDownloads`).
    var maxActiveSeeds: Int?
    /// Maximum number of torrents active (not paused) overall — libtorrent's
    /// `active_limit` hard cap over the downloading and seeding limits
    /// together; `nil` = UNLIMITED (same -1 sentinel). Passing -1 here is
    /// what makes an unlimited `maxActiveSeeds` HONEST: with libtorrent's
    /// own default (500) the hard cap would silently bound "unlimited"
    /// seeding at 500. The per-torrent announce protections
    /// (active_dht_limit / active_tracker_limit / active_lsd_limit) are
    /// untouched by this field.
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
/// boundary addition — the frozen surface only expressed these at
/// construction, but the settings screen needs to change them live.
///
/// UNLIMITED is `nil`, mapped to libtorrent's documented sentinel —
/// settings_pack.hpp @ 87b77c0:1403, "Setting the value to -1 means
/// unlimited" (session_impl.cpp @ 87b77c0:4225-4230 treats ANY negative as
/// unlimited, mapping it to INT_MAX) — so "unlimited" here is the real
/// semantics, not a clamped approximation.
///
/// SCOPE: the limits govern AUTO-MANAGED torrents only. Hard-paused or
/// stopped torrents sit outside the queue manager's lists entirely and never
/// count (torrent.cpp @ 87b77c0:8895 — the lists admit only
/// `is_auto_managed() && !has_error()` torrents); a QUEUED torrent (the
/// queue manager's own graceful pause) stays a list member and keeps its
/// slot-claim readiness.
///
/// ADD-TIMING QUIRK: libtorrent's add-time early re-queue heuristic reads
/// the RAW settings values (session_impl.cpp @ 87b77c0:5221-5238 —
/// `settings().get_int`, not the negative-to-INT_MAX reader), so with BOTH
/// limits unlimited (-1) the early trigger is skipped; the 30 s
/// `auto_manage_interval` tick (settings_pack.cpp @ 87b77c0:278) is the
/// backstop, and `files_checked` (torrent.cpp @ 87b77c0:9293-9297) forces
/// a recalculation when each auto-managed torrent's check completes.
/// Harmless in practice: the skip only happens when both limits are
/// unlimited — and then there's nothing for the queue manager to pause —
/// while any finite limit makes the early trigger fire on add.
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