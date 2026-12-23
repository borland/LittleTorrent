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
// (handle objects live in LibTorrentTorrent.swift); piece 2f implements the
// alert loop that turns bridge alerts into `EngineEvent` deliveries. Members
// owned by later pieces (2g–2j) are honest stubs — they throw or return empty —
// until those pieces land. The protocol surface itself is never changed from
// here (frozen at 2b's commit).
//
// Decision 2a-Q3(b): ONE serial DispatchQueue owns all libtorrent/bridge
// session access; the public API is `async`; events are delivered to
// `@MainActor` handler closures by the ~100 ms alert-popping loop below. The
// protocol's synchronous properties (engineInfo, capabilities) resolve
// stateless bridge facts once at init — they touch no session state, so they
// need no queue.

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
    /// A per-torrent file-list query failed (torrent removed, no metadata yet,
    /// or the bridge refused the query) — piece 2g.
    case fileQueryFailed(id: TorrentID)
    /// A per-torrent file-priority query failed — piece 2g.
    case prioritiesQueryFailed(id: TorrentID)
    /// `setFileSelection(indices:enabled:)` was given an index outside
    /// `[0, fileCount)` — the protocol's "throws if an index is out of range".
    case invalidFileIndex(id: TorrentID, index: Int)
    /// The bridge refused a file-priority write — piece 2g.
    case fileSelectionFailed(id: TorrentID)
    /// A per-torrent piece-status query failed (torrent removed, no metadata
    /// yet, or the bridge refused the query) — piece 2g.
    case pieceQueryFailed(id: TorrentID)
    /// A per-torrent peer-list query failed (torrent removed, or the bridge
    /// refused the query) — piece 2h. An EMPTY peer list is not a failure: it
    /// is the normal state for a torrent that cannot announce.
    case peerQueryFailed(id: TorrentID)
    /// A per-torrent tracker-list query failed (torrent removed, or the bridge
    /// refused the query) — piece 2h. An EMPTY tracker list is not a failure:
    /// it is the honest answer for a torrent with no announce URL.
    case trackerQueryFailed(id: TorrentID)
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
    // The ~100 ms alert-popping timer (decision 2a-Q3(b)). Armed in start(),
    // cancelled in stop(); queue-confined like everything above.
    private var alertTimer: DispatchSourceTimer?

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
                // Piece 2f: the alert loop starts with the session.
                self.armAlertTimer()
                continuation.resume()
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                // Cancel the alert loop BEFORE tearing the session down, so no
                // pop can race the teardown.
                self.stopAlertTimer()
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
                // Piece 2f lands the delivery side: the ~100 ms alert-popping
                // loop on this queue maps bridge alerts onto EngineEvent values
                // and hops them to @MainActor (decision 2a-Q3(b), and the
                // plain-closures choice recorded in EngineEvent.swift). Storing
                // the handler is all registration has to do.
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

    // MARK: - Alerts + event loop (piece 2f)

    /// Arms the ~100 ms alert-popping timer on the engine's serial queue.
    ///
    /// Decision 2a-Q3(b): one serial queue owns all libtorrent/bridge access
    /// and an internal timer pops alerts — the canonical libtorrent polling
    /// pattern. Must be called on `queue`.
    private func armAlertTimer() {
        stopAlertTimer()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in
            // Fires on `queue`, so the single-queue rule holds.
            self?.drainAlerts()
        }
        timer.resume()
        alertTimer = timer
    }

    /// Cancels the alert timer. Must be called on `queue`.
    private func stopAlertTimer() {
        alertTimer?.cancel()
        alertTimer = nil
    }

    /// Pops the session's pending alerts and delivers the mapped events.
    ///
    /// Runs on the engine's serial queue. Alerts are popped whether or not a
    /// handler is registered: libtorrent's alert queue is bounded and drops
    /// alerts when it overflows, so draining unconditionally keeps it bounded.
    /// With no handler registered the mapped events are simply discarded.
    private func drainAlerts() {
        guard let session = session else { return }
        // The bridge copies every fact out of each libtorrent alert *within*
        // the pop — the session owns those objects and they stay valid only
        // until the next pop — so the LTAlerts below outlive the call safely.
        let alerts = session.popAlerts()
        guard !alerts.isEmpty else { return }
        var events: [EngineEvent] = []
        events.reserveCapacity(alerts.count)
        for alert in alerts {
            if let event = Self.mapAlert(alert) {
                events.append(event)
            }
        }
        guard !events.isEmpty, let handler = eventHandler else { return }
        // Decision 2a-Q3(b) + EngineEvent.swift: delivery is a plain
        // @MainActor handler closure, NOT an AsyncStream. One Task per pop
        // keeps the events of a single pop in order.
        Task { @MainActor in
            for event in events {
                handler(event)
            }
        }
    }

    /// Maps a raw bridge alert onto the frozen 2b event set, or nil when the
    /// alert carries no event.
    ///
    /// All interpretation lives here (Swift); the Obj-C++ bridge only reports
    /// which libtorrent alert it was and copies out the raw facts
    /// (thin-and-mechanical rule).
    private static func mapAlert(_ alert: LTAlert) -> EngineEvent? {
        switch alert.kind {
        case .addTorrent:
            // add_torrent_alert is posted for EVERY add attempt, successful or
            // not; a non-empty message is libtorrent's add error, and a failed
            // add must not be reported as EngineEvent.torrentAdded.
            guard alert.message.isEmpty,
                  let torrentID = Self.alertTorrentID(alert) else { return nil }
            return .torrentAdded(id: torrentID)
        case .metadataReceived:
            guard let torrentID = Self.alertTorrentID(alert) else { return nil }
            return .metadataReceived(id: torrentID)
        case .torrentChecked:
            guard let torrentID = Self.alertTorrentID(alert) else { return nil }
            return .hashChecked(id: torrentID)
        case .stateChanged:
            guard let torrentID = Self.alertTorrentID(alert) else { return nil }
            // Same state_t numeric set the status snapshot maps.
            return .stateChanged(id: torrentID,
                                 state: LibTorrentTorrent.mapStateRaw(alert.stateRaw))
        case .torrentFinished:
            guard let torrentID = Self.alertTorrentID(alert) else { return nil }
            return .torrentFinished(id: torrentID)
        case .torrentPaused:
            guard let torrentID = Self.alertTorrentID(alert) else { return nil }
            // Unambiguous: the torrent is paused.
            return .stateChanged(id: torrentID, state: .paused)
        case .torrentResumed:
            // Deliberately NO event. torrent_resumed_alert carries no resulting
            // state, and inventing one would be a guess; real transitions
            // arrive via state_changed_alert, and state/progress is polled
            // through Torrent.status() anyway (progress is never evented).
            return nil
        case .saveResumeData:
            guard let torrentID = Self.alertTorrentID(alert) else { return nil }
            return .resumeDataSaved(id: torrentID)
        case .saveResumeDataFailed:
            guard let torrentID = Self.alertTorrentID(alert) else { return nil }
            return .resumeDataFailed(id: torrentID, message: alert.message)
        case .log:
            return .sessionLog(message: alert.message)
        case .sessionError:
            return .sessionLog(message: alert.message)
        default:
            // LTAlertKind is an NS_ENUM imported from Obj-C, so Swift treats it
            // as possibly carrying unknown values — exhaustive-without-default
            // is a warning here and an error in the Swift 6 language mode.
            // Dropping an unrecognised kind is the honest behaviour: the bridge
            // only ever emits the cases above.
            return nil
        }
    }

    /// The torrent an alert is attributable to, or nil when it carries no id.
    ///
    /// Log/session-error alerts are session-level, and libtorrent warns that a
    /// torrent alert's handle "may be invalid" by the time it is received —
    /// dropping such an alert beats attributing it to a guessed torrent.
    private static func alertTorrentID(_ alert: LTAlert) -> TorrentID? {
        alert.torrentID.isEmpty ? nil : alert.torrentID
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