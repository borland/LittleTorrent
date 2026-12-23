import Foundation

// LibTorrent engine implementation (piece 2d).
//
// Decision 2a-Q1(a): this directory (app/Sources/EngineLibtorrent/) is the
// ONLY Swift code permitted to touch the Obj-C++ bridge. The boundary is
// enforced by audit greps, not the compiler.
//
// The engine conforms to the frozen 2b `TorrentEngine` protocol. Piece 2d
// implements lifecycle (start/stop), engine info, and capabilities by wrapping
// `LTSession`; piece 2e implements add/remove and the torrent-access lookups
// (handle objects live in LibTorrentTorrent.swift). Members owned by later
// pieces (2f–2j) are honest stubs — they throw or return empty — until those
// pieces land. The protocol surface itself is never changed from here
// (frozen at 2b's commit).
//
// Decision 2a-Q3(b): ONE serial DispatchQueue owns all libtorrent/bridge
// session access; the public API is `async`; events will be delivered to
// `@MainActor` handler closures once the alert loop lands (2f). The protocol's
// synchronous properties (engineInfo, capabilities) resolve stateless bridge
// facts once at init — they touch no session state, so they need no queue.

// MARK: - Errors

/// Implementation-level errors for `LibTorrentEngine`. Deliberately NOT part
/// of the frozen protocol surface — protocol callers only ever see `Error`.
enum LibTorrentEngineError: Error {
    /// `start(settings:)` called while a session is already running.
    case alreadyRunning
    /// The bridge reported session construction failure (reason on stderr).
    case sessionStartFailed
    /// A protocol member owned by a later piece was called before it landed.
    case notImplemented(member: String)
    /// An add/remove/lookup member was called without a running session.
    case sessionNotRunning
    /// The bridge reported an add failure (reason on stderr).
    case addFailed
    /// `removeTorrent(id:)` was given an unknown `TorrentID`.
    case torrentNotFound(id: TorrentID)
    /// The bridge refused to remove a torrent the engine believed existed.
    case removalFailed(id: TorrentID)
    /// A per-torrent status query failed (torrent removed, or the bridge
    /// refused the query).
    case statusFailed(id: TorrentID)
}

// MARK: - Engine

final class LibTorrentEngine: TorrentEngine, @unchecked Sendable {

    // Decision 2a-Q3(b): every LTSession call happens on this serial queue.
    private let queue = DispatchQueue(label: "engine.libtorrent.serial")

    // Queue-confined state: every read and write happens inside a `queue.async`
    // block, so the serial queue is the only synchronization needed. The class
    // is `@unchecked Sendable` on that basis; the immutable facts below are
    // resolved at init and never mutated.
    private var session: LTSession?
    private var settings: SessionSettings?
    private var eventHandler: EngineEventHandler?
    // TorrentID -> handle object, queue-confined like everything above.
    private var torrents: [TorrentID: LibTorrentTorrent] = [:]

    // Immutable, stateless bridge facts resolved once at init.
    private let engineInfoValue: EngineInfo
    private let capabilitiesValue: EngineCapabilities

    init() {
        // LTSession.engineVersion()/capabilities() are class-level facts about
        // the linked libtorrent — they touch no session state, so resolving
        // them here (off-queue) is safe and keeps the protocol's synchronous
        // properties trivial.
        engineInfoValue = EngineInfo(
            engineID: "libtorrent",
            versionString: LTSession.engineVersion()
        )
        let bridgeCaps = LTSession.capabilities()
        var caps: EngineCapabilities = []
        if bridgeCaps.dht { caps.insert(.dht) }
        if bridgeCaps.peerEncryptionMSEPE { caps.insert(.peerEncryptionMSEPE) }
        if bridgeCaps.httpsTrackers { caps.insert(.httpsTrackers) }
        capabilitiesValue = caps
    }

    // MARK: Identity & capabilities

    var engineInfo: EngineInfo { engineInfoValue }

    var capabilities: EngineCapabilities { capabilitiesValue }

    // MARK: Lifecycle

    func start(settings: SessionSettings) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.session == nil else {
                    continuation.resume(throwing: LibTorrentEngineError.alreadyRunning)
                    return
                }
                let bridge = LTSession(
                    savePath: settings.savePath.path,
                    dhtEnabled: settings.dhtEnabled
                )
                guard bridge.start() else {
                    continuation.resume(throwing: LibTorrentEngineError.sessionStartFailed)
                    return
                }
                self.session = bridge
                // Retained for later pieces: resumeDirectory / listenPort /
                // maxActive* are consumed by 2i (queueing settings) and 2j
                // (session-state persistence). Piece 2d maps only savePath and
                // DHT — the full surface LTSession's init accepts.
                self.settings = settings
                continuation.resume()
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                // Synchronous teardown inside the bridge (~lt::session blocks
                // until its internal threads finish).
                self.session?.stop()
                self.session = nil
                self.settings = nil
                // The session is destroyed, so every handle object is dead.
                // (2j restores torrents from persisted session state on the
                // next start — the protocol's "torrents are not removed"
                // refers to on-disk data and resume state, not live handles.)
                self.torrents = [:]
                continuation.resume()
            }
        }
    }

    // MARK: Events

    func setEventHandler(_ handler: EngineEventHandler?) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                // Stored now; delivery through the ~100 ms alert-popping loop
                // on @MainActor lands with piece 2f (decision 2a-Q3(b), and
                // the plain-closures choice recorded in EngineEvent.swift).
                self.eventHandler = handler
                continuation.resume()
            }
        }
    }

    // MARK: Adding & removing (piece 2e)

    func addTorrent(data: Data, options: TorrentAddOptions) async throws -> TorrentID {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<TorrentID, Error>) in
            queue.async {
                guard let session = self.session else {
                    continuation.resume(throwing: LibTorrentEngineError.sessionNotRunning)
                    return
                }
                // nil return = the bridge reported failure (reason on stderr).
                guard let id = session.addTorrentFile(
                    data,
                    savePath: options.savePath.path,
                    paused: options.paused,
                    downloadLimit: options.downloadLimit ?? -1,
                    uploadLimit: options.uploadLimit ?? -1,
                    resumeData: options.resumeData
                ) else {
                    continuation.resume(throwing: LibTorrentEngineError.addFailed)
                    return
                }
                self.torrents[id] = LibTorrentTorrent(id: id, session: session, queue: self.queue)
                continuation.resume(returning: id)
            }
        }
    }

    func addMagnet(link: String, options: TorrentAddOptions) async throws -> TorrentID {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<TorrentID, Error>) in
            queue.async {
                guard let session = self.session else {
                    continuation.resume(throwing: LibTorrentEngineError.sessionNotRunning)
                    return
                }
                guard let id = session.addMagnet(
                    link,
                    savePath: options.savePath.path,
                    paused: options.paused,
                    downloadLimit: options.downloadLimit ?? -1,
                    uploadLimit: options.uploadLimit ?? -1,
                    resumeData: options.resumeData
                ) else {
                    continuation.resume(throwing: LibTorrentEngineError.addFailed)
                    return
                }
                self.torrents[id] = LibTorrentTorrent(id: id, session: session, queue: self.queue)
                continuation.resume(returning: id)
            }
        }
    }

    func removeTorrent(id: TorrentID, deleteFiles: Bool) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let session = self.session else {
                    continuation.resume(throwing: LibTorrentEngineError.sessionNotRunning)
                    return
                }
                // Unknown id -> the protocol's "throws if id is unknown".
                // hasTorrent and removeTorrent run on the same serial queue,
                // so there is no check-then-act race between them.
                guard session.hasTorrent(id) else {
                    continuation.resume(throwing: LibTorrentEngineError.torrentNotFound(id: id))
                    return
                }
                guard session.removeTorrent(id, deleteFiles: deleteFiles) else {
                    continuation.resume(throwing: LibTorrentEngineError.removalFailed(id: id))
                    return
                }
                self.torrents[id] = nil
                continuation.resume()
            }
        }
    }

    // MARK: Torrent access

    func torrents() async -> [TorrentID: any Torrent] {
        await withCheckedContinuation {
            (continuation: CheckedContinuation<[TorrentID: any Torrent], Never>) in
            queue.async {
                // Explicit existential upcast — Swift does not implicitly
                // convert dictionaries of concrete types to `any Torrent`.
                continuation.resume(
                    returning: self.torrents.mapValues { torrent -> any Torrent in torrent })
            }
        }
    }

    func torrent(id: TorrentID) async -> (any Torrent)? {
        await withCheckedContinuation {
            (continuation: CheckedContinuation<(any Torrent)?, Never>) in
            queue.async {
                continuation.resume(returning: self.torrents[id])
            }
        }
    }

    // MARK: - Members owned by later pieces (honest stubs until 2f–2j land)

    func setGlobalDownloadLimit(bytesPerSecond: Int?) async {
        // Piece 2i owns global speed limits.
    }

    func setGlobalUploadLimit(bytesPerSecond: Int?) async {
        // Piece 2i owns global speed limits.
    }

    func globalDownloadLimit() async -> Int? {
        // Piece 2i owns global speed limits; nil = "no limit in effect".
        nil
    }

    func globalUploadLimit() async -> Int? {
        nil
    }

    func saveSessionState() async throws {
        throw LibTorrentEngineError.notImplemented(member: "saveSessionState (piece 2j)")
    }
}