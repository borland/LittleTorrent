// LittleTorrent — engine boundary: session-level value types.
//
// Piece 2b. Pure Swift only: no bridge/Obj-C imports, no engine-implementation
// concepts. Foundation is limited to portable types (Data, URL, Date).
// The UI interacts with the engine exclusively through these types and the
// protocols in EngineProtocols.swift — nothing here names an implementation.

import Foundation

// MARK: - Torrent identity

/// Engine-owned torrent identity: the info-hash as a **lowercase-hex string**
/// (e.g. `f6a86eee64d65f3f970f22f64e584dfbf3a76d84`, 40 characters for
/// v1 torrents). Deliberately a plain string alias rather than an opaque
/// handle — implementations must be able to hand these across the eventual
/// bridge as annotated `NSString`s without wrapper types.
typealias TorrentID = String

// MARK: - Engine identity & capabilities

/// Static facts about the engine behind the protocol.
struct EngineInfo: Sendable, Hashable {
    /// Stable identifier for the engine implementation (e.g. `"littorrent-engine"`).
    var engineID: String
    /// Human-readable engine version string (e.g. `"2.1.3.0"`).
    var versionString: String
}

/// Feature flags the engine can honestly report at runtime. The UI should
/// consult these rather than assuming a feature exists — capabilities may
/// differ across engine implementations.
///
/// Note: crypto-backend identity is deliberately **not** part of this set.
/// The UI only ever sees feature flags such as HTTPS-tracker support, never
/// which cryptographic backend provides them.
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
    /// Maximum number of torrents downloading simultaneously; `nil` = no
    /// engine-level cap.
    var maxActiveDownloads: Int?
    /// Maximum number of torrents seeding simultaneously; `nil` = no
    /// engine-level cap.
    var maxActiveSeeds: Int?
    /// Maximum number of torrents active (not paused) overall; `nil` = no
    /// engine-level cap.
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