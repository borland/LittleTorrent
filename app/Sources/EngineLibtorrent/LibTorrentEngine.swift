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
// alert loop that turns bridge alerts into `EngineEvent` deliveries; piece 2i
// implements the four session-wide speed-limit members and applies the frozen
// SessionSettings' queuing limits at start. Members owned by later pieces
// (2j) are honest stubs — they throw or return empty — until those pieces
// land. The protocol surface itself is never changed from here (frozen at
// 2b's commit).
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
    /// The bridge refused a session-wide rate-limit write (no running session)
    /// — piece 2i. The protocol's `setGlobal*Limit` members are NOT throwing,
    /// so this is recorded on stderr rather than surfaced; it exists so the
    /// failure is not silent in the code path that logs it.
    case globalLimitFailed(kind: String)
    /// The bridge refused a per-torrent rate-limit write — piece 2i.
    case limitChangeFailed(id: TorrentID, kind: String)
    /// A per-torrent rate-limit query could not be answered (torrent removed,
    /// or the bridge refused the query) — piece 2i.
    case limitQueryFailed(id: TorrentID, kind: String)
    /// The bridge refused a pause request — piece 2i.
    case pauseFailed(id: TorrentID)
    /// The bridge refused a resume request — piece 2i.
    case resumeFailed(id: TorrentID)
    /// The bridge refused a queue-position move or auto-manage toggle —
    /// piece 2i.
    case queueOperationFailed(id: TorrentID, operation: String)
    /// `setQueuePosition(_:)` was given a negative position — the protocol's
    /// "throws if the position is invalid".
    case invalidQueuePosition(id: TorrentID, position: Int)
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
                // Piece 2i: the frozen SessionSettings DOES carry the three
                // queuing limits, so they are applied here rather than left
                // unconsumed. `nil` becomes -1, the bridge's "not specified"
                // sentinel, which leaves libtorrent's own default in place.
                let bridge = LTSession(
                    savePath: settings.savePath.path,
                    dhtEnabled: settings.dhtEnabled,
                    activeDownloads: settings.maxActiveDownloads ?? -1,
                    activeSeeds: settings.maxActiveSeeds ?? -1,
                    activeLimit: settings.maxActiveTorrents ?? -1
                )
                guard bridge.start() else {
                    continuation.resume(throwing: LibTorrentEngineError.sessionStartFailed)
                    return
                }
                self.session = bridge
                // resumeDirectory / listenPort are still consumed by 2j
                // (session-state persistence).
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

    // MARK: Global speed limits (piece 2i)

    /// libtorrent's documented "unlimited" value for a session rate-limit
    /// setting. It is **0, not -1** — settings_pack.hpp @ f842b09:1685 says
    /// "A value of 0 means unlimited", and that is also libtorrent's own
    /// default (settings_pack.cpp @ f842b09). Sending -1 here would install a
    /// nonsensical negative throttle instead of removing one.
    private static let unlimitedSessionLimit = 0

    /// Sets the session-wide download limit. `nil` removes it.
    ///
    /// The write is asynchronous inside libtorrent (`session_handle::apply_settings`
    /// posts to the network thread), so the protocol's non-throwing setter
    /// cannot report a delayed failure — the bridge prints the reason on stderr
    /// instead. Readers must poll: `globalDownloadLimit()` can legitimately
    /// return the previous value for a short while after this returns.
    func setGlobalDownloadLimit(bytesPerSecond: Int?) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                guard let session = self.session else {
                    Self.logLimitFailure("download", reason: "no running session")
                    continuation.resume()
                    return
                }
                if !session.setGlobalDownloadLimit(bytesPerSecond ?? Self.unlimitedSessionLimit) {
                    Self.logLimitFailure("download", reason: "bridge refused the write")
                }
                continuation.resume()
            }
        }
    }

    /// Sets the session-wide upload limit. `nil` removes it. See
    /// `setGlobalDownloadLimit` for the async caveat.
    func setGlobalUploadLimit(bytesPerSecond: Int?) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                guard let session = self.session else {
                    Self.logLimitFailure("upload", reason: "no running session")
                    continuation.resume()
                    return
                }
                if !session.setGlobalUploadLimit(bytesPerSecond ?? Self.unlimitedSessionLimit) {
                    Self.logLimitFailure("upload", reason: "bridge refused the write")
                }
                continuation.resume()
            }
        }
    }

    /// The session-wide download limit, or `nil` when unlimited.
    ///
    /// libtorrent reports 0 for "unlimited", and the protocol has no way to
    /// express a 0-byte limit, so any non-positive value reads as `nil`.
    func globalDownloadLimit() async -> Int? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Int?, Never>) in
            queue.async {
                guard let session = self.session else {
                    continuation.resume(returning: nil)
                    return
                }
                let raw = session.globalDownloadLimit()
                // -1 is the bridge's "no session" sentinel; it must not be
                // reported as a limit either.
                continuation.resume(returning: raw <= 0 ? nil : raw)
            }
        }
    }

    /// The session-wide upload limit, or `nil` when unlimited.
    func globalUploadLimit() async -> Int? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Int?, Never>) in
            queue.async {
                guard let session = self.session else {
                    continuation.resume(returning: nil)
                    return
                }
                let raw = session.globalUploadLimit()
                continuation.resume(returning: raw <= 0 ? nil : raw)
            }
        }
    }

    /// Reports a global-limit failure without throwing. The protocol's
    /// `setGlobal*Limit` members are non-throwing, so there is no channel to
    /// report through; silence would be worse than a line on stderr.
    private static func logLimitFailure(_ kind: String, reason: String) {
        FileHandle.standardError.write(
            Data("LibTorrentEngine: global \(kind) limit not applied: \(reason)\n".utf8))
    }

    // MARK: - Members owned by later pieces (honest stubs until 2j lands)

    func saveSessionState() async throws {
        throw LibTorrentEngineError.notImplemented(member: "saveSessionState (piece 2j)")
    }
}