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
// SessionSettings' queuing limits at start; piece 2j implements session-state
// persistence (start loads / stop saves under SessionSettings.resumeDirectory,
// saveSessionState()), the resume-data request correlation in the alert loop,
// and consumes SessionSettings.listenPort. The protocol surface itself is
// never changed from here (frozen at 2b's commit).
//
// Decision 2a-Q3(b): ONE serial DispatchQueue owns all libtorrent/bridge
// session access; the public API is `async`; events are delivered to
// `@MainActor` handler closures by the 200 ms alert-popping loop below
// (idle-CPU gating, 2026-12-27: the loop is CANCELLED while nothing needs
// it — see `needsAttention` / `wakeAlertLoop` — and re-armed by every
// state-affecting mutation). The protocol's synchronous properties
// (engineInfo, capabilities) resolve stateless bridge facts once at init —
// they touch no session state, so they need no queue.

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
    /// A per-torrent piece-availability query failed (torrent removed, no
    /// metadata yet, or the bridge refused the query) — availability-grid
    /// redux, 2026-12-26. An EMPTY result is NOT a failure: it is the
    /// honest "engine is not tracking availability" answer.
    case pieceAvailabilityQueryFailed(id: TorrentID)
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
    /// The bridge refused a resume-data request (no session, or the torrent
    /// is unknown/already removed) — piece 2j.
    case resumeDataRequestFailed(id: TorrentID)
    /// A resume-data request was made while one was already pending for the
    /// same torrent — piece 2j. libtorrent posts one alert per request, so
    /// correlating two concurrent alerts by torrent id would be ambiguous.
    case resumeDataAlreadyPending(id: TorrentID)
    /// A resume-data request received no alert within the bounded window —
    /// piece 2j. A request that silently never resolves is worse than one
    /// that errors, so the registry's per-request timer fails it rather than
    /// letting the caller hang forever.
    case resumeDataTimedOut(id: TorrentID)
    /// libtorrent answered a resume-data request with a
    /// `save_resume_data_failed_alert`; `message` is libtorrent's reason —
    /// piece 2j. The same reason is also surfaced as
    /// `EngineEvent.resumeDataFailed`.
    case resumeDataGenerationFailed(id: TorrentID, message: String)
    /// The session was stopped while a resume-data request was still
    /// pending — piece 2j. No further alert can arrive after teardown, so
    /// the request is failed rather than hung.
    case resumeDataSessionStopped(id: TorrentID)
    /// Session state could not be written to the resume directory — piece
    /// 2j. `stop()` is non-throwing in the frozen protocol, so its own write
    /// failure is logged to stderr instead of surfaced; this case is what
    /// the explicit `saveSessionState()` throws.
    case sessionStateWriteFailed
}

// MARK: - Pending resume-data requests (piece 2j)

/// Correlates in-flight `save_resume_data` requests with the alerts that
/// answer them.
///
/// Why this exists: `torrent_handle::save_resume_data()` is ASYNCHRONOUS —
/// the blob arrives later as a `save_resume_data_alert` through the engine's
/// alert loop, while the frozen protocol delivers it as the completion of
/// `Torrent.saveResumeData()`. The 2b event set's `resumeDataSaved(id:)`
/// carries no blob, so the engine must map the incoming alert back to the
/// request that produced it: this table keys pending continuations by
/// TorrentID and is drained from inside `drainAlerts`.
///
/// No request hangs forever: every registration schedules a bounded timer
/// on the engine's serial queue that fails the request with
/// `resumeDataTimedOut` if no alert has completed it by then (a resume-data
/// request that silently never resolves is worse than one that errors). The
/// per-request token guards against a stale timer cancelling a NEWER request
/// that replaced this one after a timeout fired.
///
/// Thread-safety: in practice every call happens on the engine's serial
/// queue (request registration, alert drain, and stop all run there); the
/// lock is belt-and-braces (the same pattern as SelfTest's SyncFlag) so the
/// class is safe by construction rather than by call-site discipline alone.
final class ResumeRequestRegistry: @unchecked Sendable {

    private struct Pending {
        let continuation: CheckedContinuation<Data, Error>
        let token: UUID
    }

    /// The engine's serial queue — expiry timers fire on it.
    private let queue: DispatchQueue
    /// Bounded window for one request, in seconds. libtorrent answers a
    /// well-formed request in well under a second (the alert loop pops every
    /// ~200 ms while armed — idle-CPU gating, 2026-12-27); the bound exists
    /// so a missing or misattributed alert fails the request instead of
    /// hanging the caller.
    private let timeout: TimeInterval

    private let lock = NSLock()
    private var pending: [TorrentID: Pending] = [:]

    /// Whether any request is in flight (idle-CPU gating, 2026-12-27): the
    /// engine's alert-loop gate keeps the loop armed while a resume-data
    /// request is pending — its completing alert can ONLY be drained by the
    /// loop, so disarming mid-flight would fail the request via the timeout
    /// instead of delivering the blob (the quit path's persistTorrentStates
    /// requests blobs for torrents that may all be held/paused, i.e. the
    /// attention set may be empty exactly when this matters).
    var hasPending: Bool {
        lock.lock(); defer { lock.unlock() }
        return !pending.isEmpty
    }

    init(queue: DispatchQueue, timeout: TimeInterval = 10) {
        self.queue = queue
        self.timeout = timeout
    }

    /// Registers a pending request. Throws `resumeDataAlreadyPending` when
    /// one is already in flight for `id` — libtorrent posts one alert per
    /// request, so two concurrent requests for the same torrent could not be
    /// correlated unambiguously.
    func begin(id: TorrentID,
               continuation: CheckedContinuation<Data, Error>) throws {
        lock.lock()
        if pending[id] != nil {
            lock.unlock()
            throw LibTorrentEngineError.resumeDataAlreadyPending(id: id)
        }
        let token = UUID()
        pending[id] = Pending(continuation: continuation, token: token)
        lock.unlock()
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.expire(id: id, token: token)
        }
    }

    /// Completes the pending request for `id` with `data`, if any. A no-op
    /// when no request is pending — auto-persisted saves (alerts with no
    /// explicit waiter) still get their blob persisted and their event
    /// emitted by the caller.
    func complete(id: TorrentID, data: Data) {
        lock.lock()
        let entry = pending.removeValue(forKey: id)
        lock.unlock()
        entry?.continuation.resume(returning: data)
    }

    /// Fails the pending request for `id` with `error`, if any.
    func fail(id: TorrentID, error: Error) {
        lock.lock()
        let entry = pending.removeValue(forKey: id)
        lock.unlock()
        entry?.continuation.resume(throwing: error)
    }

    /// Fails every pending request. Called from `stop()`, where the session
    /// is about to be torn down and no further alert can arrive — a request
    /// left pending there could never be answered.
    func cancelAll(_ errorFor: (TorrentID) -> Error) {
        lock.lock()
        let entries = pending
        pending = [:]
        lock.unlock()
        for (id, entry) in entries {
            entry.continuation.resume(throwing: errorFor(id))
        }
    }

    /// The bounded failure path: fails the request only if THIS request is
    /// still the one pending for `id` (the token check) — an already
    /// completed, failed, or replaced request must not be touched.
    private func expire(id: TorrentID, token: UUID) {
        lock.lock()
        guard let entry = pending[id], entry.token == token else {
            lock.unlock()
            return
        }
        pending[id] = nil
        lock.unlock()
        entry.continuation.resume(
            throwing: LibTorrentEngineError.resumeDataTimedOut(id: id))
    }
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
    // The 200 ms alert-popping timer (decision 2a-Q3(b); cadence raised from
    // ~100 ms by the 2026-12-27 idle-CPU requirement). Armed in start(),
    // cancelled in stop() — AND cancelled by the idle gate below whenever no
    // torrent needs attention and no resume-data request is pending;
    // queue-confined like everything above.
    private var alertTimer: DispatchSourceTimer?

    // Idle-CPU gating (2026-12-27 requirement: "only run the timer when there
    // is at least one active torrent"): the torrents the alert loop must keep
    // running FOR. Queue-confined. CONSERVATIVE BY DESIGN (over-approximates
    // "active" — a stale `true` costs CPU, a stale `false` would STARVE the
    // loop, so every uncertain path inserts):
    //  - an add seeds the set from ONE status probe (skipped only for a
    //    torrent that is DEFINITIVELY idle: paused AND not auto-managed —
    //    the held shape (out of the queue manager's hands) libtorrent's
    //    queue manager never touches);
    //  - every state-affecting mutation (LibTorrentTorrent's pause/resume/
    //    setAutoManage/queue-position/file-selection hooks, via
    //    `noteTorrentMutation`) inserts its torrent — with a bounded stale
    //    re-probe (`staleProbes`), because libtorrent's mutators are async
    //    and the seeding read can be pre-mutation;
    //  - drained alerts maintain it: a stateChanged/torrentFinished alert
    //    inserts (state_t carries no paused — such an alert IS active work);
    //    a torrentPaused alert re-probes and removes ONLY on a definitive
    //    idle observation (a bare pause() on an auto-managed torrent reads
    //    .queued — queue-manager-eligible — and MUST stay: the queue manager
    //    may start it with no user action, and that promotion arrives as an
    //    alert this loop must drain). NOTE (2026-12-27 pause/stop fix): the
    //    app's Pause action no longer takes this path — it clears
    //    auto-manage first, so its pause reads .paused and drops here; the
    //    engine's own bare pause() semantics are unchanged.
    // Removal from the set happens ONLY on a positive definitely-idle
    // observation or removal of the torrent — never on a guess. The set
    // emptying (with no pending resume request) is what cancels the timer;
    // `wakeAlertLoop()` re-arms it from every mutation.
    private var needsAttention: Set<TorrentID> = []

    /// The alert-loop cadence in seconds (200 ms — the 2026-12-27 idle-CPU
    /// requirement, raised from 100 ms; the rename-latency doubling this
    /// causes was reviewed and ruled harmless). Exposed for the unit pin
    /// `testAlertDrainIntervalIs200Milliseconds` (reading the static never
    /// touches the bridge — no session needed in tests).
    static let alertTimerInterval: TimeInterval = 0.2

    /// Ids whose attention-set membership was seeded by a MUTATION or an add
    /// (not by an alert), with the number of re-probes still allowed
    /// (idle-CPU gating). WHY THIS EXISTS: libtorrent's mutators are
    /// ASYNCHRONOUS (LibTorrentTorrent's header), so a status probe taken
    /// immediately after the bridge call can read the PRE-mutation state —
    /// and the ambiguous middle read (paused + auto-managed = "queued")
    /// must not resolve on a possibly-stale observation. Each drain
    /// re-probes these ids (one status query per id per tick, bounded):
    ///  - a DEFINITE idle read (paused && !autoManaged) -> drop from the
    ///    attention set (this is what disarms the loop for a library
    ///    restored held (paused) at launch: restoreLibrary's
    ///    setAutoManage(false) posts no torrent_paused_alert, so the alert
    ///    path alone would never drop it);
    ///  - a DEFINITE active read (not paused) -> keep watching (alerts
    ///    maintain it from here);
    ///  - the ambiguous queued read -> re-probe up to `staleProbeBudget`
    ///    drains (2 s at the 200 ms cadence), then resolve to KEEP
    ///    (queued = queue-manager-eligible; keeping is the conservative,
    ///    never-starving direction).
    private var staleProbes: [TorrentID: Int] = [:]

    /// How many drains a stale probe may take on the ambiguous queued read
    /// before resolving to KEEP (10 x 200 ms = 2 s — comfortably longer
    /// than libtorrent's async mutator latency, bounded so a genuinely
    /// queued torrent costs at most 10 extra single-torrent probes).
    private static let staleProbeBudget = 10

    /// Mutation hook handed to every `LibTorrentTorrent` this engine creates
    /// (idle-CPU gating): the handle calls it ON THE ENGINE'S SERIAL QUEUE
    /// after a state-affecting bridge mutation. The second parameter marks
    /// whether the mutation makes the torrent worth watching (true for
    /// pause/resume/auto-manage/queue-position/file-selection — every one of
    /// which can start, stop, or complete work); `saveResumeData` passes
    /// false — the resume REQUEST itself holds the gate via
    /// `ResumeRequestRegistry.hasPending`, and inserting the torrent would
    /// keep the loop armed past the quit-path blob saves forever. The
    /// closure captures the engine WEAKLY: the engine owns the handles, so a
    /// strong capture would be a retain cycle.
    private func makeMutationHook() -> @Sendable (TorrentID, Bool) -> Void {
        { [weak self] id, marksAttention in
            self?.noteTorrentMutation(id, marksAttention: marksAttention)
        }
    }

    // Piece 2j: correlates save_resume_data alerts with the pending
    // saveResumeData() requests they answer (see ResumeRequestRegistry).
    // Shared with every LibTorrentTorrent handle this engine creates.
    private let resumeRegistry: ResumeRequestRegistry

    // Piece 2j persistence layout, under SessionSettings.resumeDirectory.
    // The `resume` selftest asserts on these names, so they are the single
    // source of truth rather than a duplicated literal.
    /// File name of the persisted session state (settings + DHT state).
    static let sessionStateFileName = "session-state.dat"
    /// File name of a torrent's persisted fast-resume blob: the lowercase-hex
    /// TorrentID plus ".resume".
    static func resumeBlobFileName(id: TorrentID) -> String {
        id.lowercased() + ".resume"
    }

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
        // Piece 2j: expiry timers fire on the same serial queue that owns
        // every other bridge access (decision 2a-Q3(b)).
        resumeRegistry = ResumeRequestRegistry(queue: queue)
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
                // Piece 2j: the resume directory is the engine's persistence
                // home. The protocol says the engine creates it when absent,
                // and start() throws on an unusable path — a directory that
                // cannot be created is exactly that.
                do {
                    try FileManager.default.createDirectory(
                        at: settings.resumeDirectory, withIntermediateDirectories: true)
                } catch {
                    Self.logPersistenceFailure(
                        "resume directory \(settings.resumeDirectory.path) "
                            + "could not be created: \(error)")
                    continuation.resume(throwing: LibTorrentEngineError.sessionStartFailed)
                    return
                }
                // Piece 2j: load persisted session state when present (the
                // protocol: start "loads persisted session state from
                // settings.resumeDirectory when present"). Torrents are NOT
                // part of session state — libtorrent documents that they must
                // be restored separately — so a reload starts with zero live
                // torrents; the per-torrent blobs in the same directory are
                // the inputs for re-adding them.
                let stateURL = settings.resumeDirectory
                    .appendingPathComponent(LibTorrentEngine.sessionStateFileName)
                let stateData = try? Data(contentsOf: stateURL)
                // Piece 2i: the frozen SessionSettings DOES carry the three
                // queuing limits, so they are applied here rather than left
                // unconsumed. `nil` becomes -1 — which since the 2026-12-27
                // queue-management enhancement is libtorrent's documented
                // UNLIMITED sentinel passed THROUGH to the settings pack
                // (settings_pack.hpp @ 87b77c0:1403), matching the frozen
                // surface's own "nil = no engine-level cap" wording. (The
                // bridge's earlier "-1 = unspecified, keep libtorrent's
                // default" reading is gone — see LTSession.mm's construction
                // comment.) Piece 2j consumes listenPort the same way (the
                // frozen surface defines it: "nil lets the engine choose an
                // ephemeral port") — NOTE listenPort's -1 is still the
                // bridge's "unspecified" sentinel; only the queue limits
                // changed meaning.
                let bridge = LTSession(
                    savePath: settings.savePath.path,
                    dhtEnabled: settings.dhtEnabled,
                    activeDownloads: settings.maxActiveDownloads ?? -1,
                    activeSeeds: settings.maxActiveSeeds ?? -1,
                    activeLimit: settings.maxActiveTorrents ?? -1,
                    listenPort: settings.listenPort ?? -1
                )
                guard bridge.start(withSessionState: stateData) else {
                    continuation.resume(throwing: LibTorrentEngineError.sessionStartFailed)
                    return
                }
                self.session = bridge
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
                // Piece 2j: persist session state BEFORE teardown (the
                // protocol: stop "persists session state to the resume
                // directory before returning"). stop() is non-throwing, so a
                // write failure is logged to stderr rather than dropped.
                if let session = self.session, let dir = self.settings?.resumeDirectory {
                    if !self.writeSessionState(session, to: dir) {
                        Self.logPersistenceFailure(
                            "session state could not be written to \(dir.path)")
                    }
                }
                // Piece 2j: any resume-data request still in flight can never
                // be answered — the session is going away and the alert loop
                // is stopping. Fail them rather than hang the callers.
                self.resumeRegistry.cancelAll { id in
                    LibTorrentEngineError.resumeDataSessionStopped(id: id)
                }
                // Cancel the alert loop BEFORE tearing the session down, so no
                // pop can race the teardown.
                self.stopAlertTimer()
                // Synchronous teardown inside the bridge (~lt::session blocks
                // until its internal threads finish).
                self.session?.stop()
                self.session = nil
                self.settings = nil
                // The session is destroyed, so every handle object is dead.
                // Torrents are NOT restored from session state on the next
                // start (libtorrent: they are not part of it); the protocol's
                // "torrents are not removed" refers to on-disk data and the
                // per-torrent resume blobs persisted in the resume directory,
                // which the next session can be re-added from.
                self.torrents = [:]
                // Idle-CPU gating: the attention set and its pending stale
                // probes die with the session.
                self.needsAttention = []
                self.staleProbes = [:]
                continuation.resume()
            }
        }
    }

    // MARK: Events

    func setEventHandler(_ handler: EngineEventHandler?) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                // Piece 2f lands the delivery side: the 200 ms alert-popping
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
                self.torrents[id] = LibTorrentTorrent(
                    id: id, session: session, queue: self.queue,
                    resumeRegistry: self.resumeRegistry,
                    onMutation: self.makeMutationHook())
                // ".part" naming — ADD-TIME pass (2026-12-27 idle-CPU
                // hardening): reconcile the file names SYNCHRONOUSLY here,
                // not only on the add_torrent_alert's drain. Why: a paused
                // add is auto-managed by default (the .queued shape), and
                // libtorrent's auto manager resumes auto-managed torrents
                // within the active limits (session_impl auto_manage_torrents:
                // set_paused(false)) — a born-complete torrent can finish
                // checking before the first drain ever runs, and the drain's
                // pass would then see complete=true and plan NOTHING (the
                // ".part" apply is keyed on incomplete) — the files would
                // stay under their canonical names. Running the pass at add
                // time (metadata is immediate for a file add; a magnet is a
                // no-op here until metadata_received_alert re-triggers the
                // drain pass) puts the rename on the wire before the auto
                // manager can complete anything. Idempotent: the drain pass
                // re-plans from CURRENT names and finds nothing left to do.
                self.enforcePartNaming(id)
                // Idle-CPU gating: the add ALWAYS wakes the loop (the
                // add_torrent_alert must be drained — it delivers
                // EngineEvent.torrentAdded and is the pass's backstop),
                // and seeds the attention set from ONE status probe unless
                // the add is definitively idle (paused AND not auto-managed).
                self.noteAddedTorrent(id)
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
                self.torrents[id] = LibTorrentTorrent(
                    id: id, session: session, queue: self.queue,
                    resumeRegistry: self.resumeRegistry,
                    onMutation: self.makeMutationHook())
                // Same add-time ".part" pass as addTorrent above — for a
                // metadata-less magnet it is a no-op (the pass's hasMetadata
                // guard skips it); metadata_received_alert re-triggers the
                // drain pass when the names appear.
                self.enforcePartNaming(id)
                // Same wake + seed rule as addTorrent above (a magnet add
                // posts add_torrent_alert too — the torrentAdded event and
                // the pass's backstop ride that drain).
                self.noteAddedTorrent(id)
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
                // Idle-CPU gating: a removed torrent can never need attention
                // again — drop it so the gate can settle (removing the LAST
                // watched torrent leaves the loop to cancel itself at the
                // next drain; nothing new needs draining, so no wake here).
                self.needsAttention.remove(id)
                self.staleProbes[id] = nil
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

    /// Arms the 200 ms alert-popping timer on the engine's serial queue.
    ///
    /// Decision 2a-Q3(b): one serial queue owns all libtorrent/bridge access
    /// and an internal timer pops alerts — the canonical libtorrent polling
    /// pattern. Must be called on `queue`. Unconditional arming (start()'s
    /// call): the FIRST drain evaluates the idle gate and cancels the timer
    /// again when nothing needs it — one wasted tick per session start is the
    /// deliberate price of never having to guess at arm time.
    private func armAlertTimer() {
        stopAlertTimer()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = Self.alertTimerInterval
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            // Fires on `queue`, so the single-queue rule holds.
            self?.drainAlerts()
        }
        timer.resume()
        alertTimer = timer
    }

    /// Re-arms a CANCELLED alert loop from a mutation (idle-CPU gating,
    /// 2026-12-27). Must be called on `queue`. Arms ONLY when no timer
    /// exists — an already-armed loop keeps its schedule (re-arming on every
    /// mutation would push the deadline forward and starve the drain under a
    /// burst of mutations). A no-op when the session is not running.
    private func wakeAlertLoop() {
        guard session != nil, alertTimer == nil else { return }
        armAlertTimer()
    }

    /// The idle gate (2026-12-27 requirement): called at the END of every
    /// drain (on `queue`, after the attention set has been maintained by the
    /// alerts this drain saw). Cancels the timer when NOTHING needs it — no
    /// watched torrent AND no pending resume-data request — so an idle
    /// library costs zero timer wake-ups. Every cancellation has a wake path
    /// back (see `needsAttention`'s doc and `wakeAlertLoop`).
    private func reevaluateAlertGate() {
        guard needsAttention.isEmpty, !resumeRegistry.hasPending else { return }
        stopAlertTimer()
    }

    /// Cancels the alert timer. Must be called on `queue`.
    private func stopAlertTimer() {
        alertTimer?.cancel()
        alertTimer = nil
    }

    /// Seeds the attention set from ONE status probe for a freshly added
    /// torrent, then wakes the loop. Must be called on `queue` (from the
    /// add paths). The probe is the ONE per-torrent status query the gate
    /// pays — never a per-tick one: the set is then maintained by alerts
    /// (drainAlerts) and mutations (`noteTorrentMutation`).
    private func noteAddedTorrent(_ id: TorrentID) {
        if let status = session?.status(forTorrent: id),
           // Definitively idle = paused AND not auto-managed (the held
           // shape): libtorrent's queue manager never starts such a torrent,
           // so nothing can change without an engine mutation (which wakes).
           // EVERYTHING else — active, or paused-but-auto-managed (reads
           // .queued: queue-manager-eligible, may be promoted with no user
           // action) — is watched, with a bounded stale re-probe (the add's
           // flag state can still be in flux; see `staleProbes`).
           !(status.paused && !status.autoManaged) {
            needsAttention.insert(id)
            staleProbes[id] = Self.staleProbeBudget
        }
        wakeAlertLoop()
    }

    /// The mutation hook's engine side (idle-CPU gating). Must be called on
    /// `queue` (the hook is invoked from inside LibTorrentTorrent's
    /// queue.async blocks). Inserts the torrent into the attention set when
    /// the mutation can start/stop/complete work, then wakes the loop —
    /// this is the wake-on-mutation half of the gate: it is what makes a
    /// paused-only library converge (a resume/pause/stop on ANY torrent
    /// re-arms the drain, whose alerts re-maintain the set and re-deliver
    /// events to the UI's wake-up refreshes).
    private func noteTorrentMutation(_ id: TorrentID, marksAttention: Bool) {
        if marksAttention, torrents[id] != nil {
            needsAttention.insert(id)
            // Bounded stale re-probe: the mutation is asynchronous inside
            // libtorrent, so this insert may rest on a pre-mutation read —
            // the drains re-probe until the state is definite (see
            // `staleProbes`). This is what disarms the loop after a
            // held (pause) flow that posts no torrent_paused_alert (e.g.
            // restoreLibrary's setAutoManage(false) on a paused add).
            staleProbes[id] = Self.staleProbeBudget
        }
        wakeAlertLoop()
    }

    /// One round of the stale probes (idle-CPU gating). Must be called on
    /// `queue` (from drainAlerts). Resolves each pending id per the
    /// `staleProbes` doc: definite idle -> drop from the attention set;
    /// definite active -> keep; ambiguous queued -> re-probe within the
    /// budget, then keep. A vanished torrent's probe is dropped (the
    /// attention set entry goes with it — removeTorrent already handles the
    /// normal removal path; this covers a removal racing the probe).
    private func resolveStaleProbes() {
        guard !staleProbes.isEmpty else { return }
        var resolved: [TorrentID] = []
        for (id, remaining) in staleProbes {
            guard let status = session?.status(forTorrent: id) else {
                needsAttention.remove(id)
                resolved.append(id)
                continue
            }
            if status.paused && !status.autoManaged {
                // Definitively idle — the held shape.
                needsAttention.remove(id)
                resolved.append(id)
            } else if !status.paused {
                // Definitively active work — the alerts maintain it now.
                resolved.append(id)
            } else if remaining <= 1 {
                // Budget spent on the ambiguous queued read — resolve to
                // KEEP (conservative: queue-eligible stays watched).
                resolved.append(id)
            } else {
                staleProbes[id] = remaining - 1
            }
        }
        for id in resolved { staleProbes[id] = nil }
    }

    /// Pops the session's pending alerts and delivers the mapped events.
    ///
    /// Runs on the engine's serial queue. WHILE ARMED, alerts are popped
    /// whether or not a handler is registered: libtorrent's alert queue is
    /// bounded and drops alerts when it overflows, so draining keeps it
    /// bounded; with no handler registered the mapped events are simply
    /// discarded. The idle-CPU gate (2026-12-27) cancels the LOOP only when
    /// nothing needs draining (empty attention set + no pending resume
    /// request) — and every cancellation has a wake path (add / mutation /
    /// resume-request registration re-arm via `wakeAlertLoop`), so a
    /// disarmed loop cannot strand alerts: whatever arrives meanwhile is
    /// popped at the next wake, and a library that generates no alerts and
    /// sees no mutations has nothing to strand.
    private func drainAlerts() {
        guard let session = session else { return }
        // The bridge copies every fact out of each libtorrent alert *within*
        // the pop — the session owns those objects and they stay valid only
        // until the next pop — so the LTAlerts below outlive the call safely.
        let alerts = session.popAlerts()
        guard !alerts.isEmpty else {
            // An EMPTY pop still resolves the stale probes and evaluates
            // the gate: the attention set can empty without an alert (the
            // stale probes resolving a mutation-seeded insert to definitely
            // idle, or removeTorrent dropping the last watched torrent),
            // and a quiet post-mutation library is EXACTLY the state where
            // the cancellation has to get its chance to run.
            resolveStaleProbes()
            reevaluateAlertGate()
            return
        }
        var events: [EngineEvent] = []
        events.reserveCapacity(alerts.count)
        // ".part" naming (Enhancement, 2026-12-27): the torrents this pop
        // touched — deduped, because several alerts for one torrent routinely
        // share a pop and the naming pass is idempotent but not free.
        //
        // EXCLUSION — fileRenameFailed does NOT mark its torrent touched:
        // every file_rename_failed_alert here originates from THIS app's own
        // enforcement attempt (-renameFile has exactly one caller,
        // enforcePartNaming; libtorrent renames no files by itself), so
        // including the kind would make each failed rename re-trigger the
        // pass in the very drain that produced the failure — a self-sustaining
        // retry loop (~5 Hz on the alert timer) of stderr spam and disk-job
        // churn for as long as the condition holds (e.g. permission denied),
        // with no external cause ever changing. The failure is still reported
        // honestly (mapAlert -> EngineEvent.sessionLog + stderr). The retry
        // contract (enforcePartNaming's doc): ANY OTHER alert for the torrent
        // re-plans the rename from CURRENT names, so a transient failure
        // re-applies on the next external trigger (state change, resume,
        // re-add; completion always posts state_changed_alert) and a
        // persistent failure logs once per external trigger, never
        // self-sustaining. No realistic never-retried hole: a torrent whose
        // only future alerts are rename failures is idle/paused — nothing is
        // in flight to name — and every event that can change the rename
        // condition (user action, restart, completion) is itself an alert.
        //
        // Evidence for this filter: the naming pass end-to-end (rename
        // primitive moving files, completion rename-back, resume carrying the
        // renames) is proven by the `addremove` and `resume` selftest legs,
        // and the plan's rules by PartFileNamingTests; the exclusion itself
        // is a filter over the drain loop, not unit-testable without real
        // libtorrent alerts (the test target cannot see LTAlertKind — it
        // lives in the app target's bridging header), so its regression
        // safety is the gates: build + XCTest + all six selftest legs, which
        // exercise the real alert drain and naming path.
        var touchedIDs: Set<TorrentID> = []
        for alert in alerts {
            let id = Self.alertTorrentID(alert)
            if let id, torrents[id] != nil, alert.kind != .fileRenameFailed {
                touchedIDs.insert(id)
            }
            // Idle-CPU gating (2026-12-27): maintain the attention set from
            // the alerts themselves — this is what lets the loop cancel
            // itself once the library is definitively idle, and stay armed
            // while anything can still change.
            //  - stateChanged / torrentFinished: libtorrent's state_t set
            //    carries NO paused case (a pause reads through the handle
            //    flags, not state_t), so such an alert IS active work —
            //    insert (also re-inserts a torrent the queue manager started
            //    with no user action: the promotion chain stays observable).
            //  - torrentPaused: the one alert that can mean "definitively
            //    idle" — but only on a POSITIVE probe (paused && not
            //    auto-managed). A bare pause() on an auto-managed torrent
            //    reads .queued (queue-eligible) and MUST stay watched: the
            //    queue manager may promote it later with no user action,
            //    and that promotion's state_changed alert can only be
            //    drained by this loop. (The app's Pause action clears
            //    auto-manage first — 2026-12-27 pause/stop fix — so it
            //    always probes positive; the engine's bare pause()
            //    semantics are unchanged.) The probe costs one status
            //    query per pause transition — never per tick.
            if let id, torrents[id] != nil {
                switch alert.kind {
                case .stateChanged, .torrentFinished:
                    needsAttention.insert(id)
                case .torrentPaused:
                    if let status = session.status(forTorrent: id),
                       status.paused && !status.autoManaged {
                        needsAttention.remove(id)
                    }
                default:
                    break
                }
            }
            // Piece 2j: the two resume-data kinds are handled here rather
            // than by mapAlert — the blob must be correlated to its pending
            // request and persisted BEFORE the event is emitted, because
            // EngineEvent.resumeDataSaved means "generated AND persisted".
            switch alert.kind {
            case .saveResumeData:
                if let event = handleResumeDataSaved(alert) {
                    events.append(event)
                }
            case .saveResumeDataFailed:
                if let event = handleResumeDataFailed(alert) {
                    events.append(event)
                }
            default:
                if let event = Self.mapAlert(alert) {
                    events.append(event)
                }
            }
        }
        // Idle-CPU gating: resolve the mutation-seeded stale probes (this
        // drain's tick IS their re-probe) BEFORE the gate evaluates — a
        // probe that resolves to definitely-idle is what lets an
        // otherwise-idle library cancel the timer.
        resolveStaleProbes()
        // ".part" naming pass: every torrent this pop touched gets its
        // incomplete-file names reconciled (apply ".part" while incomplete,
        // rename back at completion). Alert-driven, NOT polled: every state
        // transition libtorrent makes posts state_changed_alert, so
        // completion — the moment the rename-back must happen — always
        // arrives here; a magnet always posts metadata_received_alert. A
        // fresh add ALSO runs the pass synchronously in its add path (see
        // addTorrent/addMagnet — the auto manager can finish a born-complete
        // paused add before this drain ever runs, and the apply is keyed on
        // incomplete); this drain is the add-time pass's backstop and the
        // re-trigger for every later transition. No periodic sweep means no
        // idle CPU cost (the 2026-12-27 idle-CPU finding).
        for id in touchedIDs {
            enforcePartNaming(id)
        }
        // Idle gate (2026-12-27): evaluated AFTER the attention set has been
        // maintained by this drain's alerts — cancels the timer only when
        // nothing is left to watch and no resume-data request is pending.
        reevaluateAlertGate()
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

    // MARK: - ".part" partial-file naming (Enhancement, 2026-12-27)

    /// Reconciles one torrent's file names against the ".part" naming rule
    /// (PartFileNaming — the rule, the completion predicate and the
    /// investigation record live there).
    ///
    /// Runs on the engine's serial queue from TWO callers: the ADD paths
    /// (synchronously, right after the torrent is registered — see
    /// addTorrent/addMagnet for why the auto manager makes an add-time pass
    /// necessary) and drainAlerts (the alert-driven backstop / re-trigger).
    /// The pass is IDEMPOTENT by construction: the plan is computed from the
    /// CURRENT names libtorrent reports (which survive restarts through the
    /// resume data's "mapped_files" — write_resume_data.cpp:204, imported at
    /// add, torrent.cpp:2050), so re-running it on an already-correct state
    /// plans nothing, and a pass interrupted by quit is simply re-planned on
    /// the next trigger (any alert for the torrent OTHER than its own
    /// rename-failure alert, at latest the next state_changed when the
    /// torrent completes).
    ///
    /// Failure honesty: a rename the bridge refuses (unknown torrent, no
    /// metadata, bad index — all programming errors here) is logged to
    /// stderr; a rename libtorrent's disk thread FAILS (file moved/locked/
    /// permission) arrives as file_rename_failed_alert, is reported as an
    /// EngineEvent.sessionLog AND stderr, and is re-planned on the torrent's
    /// NEXT EXTERNAL alert — the failure alert itself deliberately does NOT
    /// re-trigger this pass (drainAlerts excludes it from touchedIDs), so a
    /// persistently failing rename logs once per external trigger instead of
    /// re-attempting ~5 times a second forever. The retry still happens
    /// because the current name is still unrenamed, so the plan still
    /// contains it whenever ANY other alert arrives (state change, resume,
    /// re-add — completion always posts state_changed_alert). The torrent
    /// keeps downloading under whatever names it has until the rename
    /// succeeds — the data is unaffected either way; only the on-disk name
    /// is at stake.
    private func enforcePartNaming(_ id: TorrentID) {
        guard let session = session else { return }
        // Metadata-less magnet: no file names exist yet — nothing to reconcile.
        // (metadata_received_alert re-triggers this pass when names appear.)
        guard let status = session.status(forTorrent: id), status.hasMetadata,
              let files = session.files(forTorrent: id) else { return }
        let complete = PartFileNaming.isComplete(stateRaw: status.stateRaw)
        let renames = PartFileNaming.plan(
            originalNames: files.map { $0.name },
            currentNames: files.map { $0.currentName },
            complete: complete)
        guard !renames.isEmpty else { return }
        for rename in renames {
            if !session.renameFile(rename.index, toName: rename.newName, forTorrent: id) {
                Self.logPersistenceFailure(
                    "part-naming: bridge refused rename of file \(rename.index) "
                        + "of \(id) to \(rename.newName)")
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
        case .saveResumeData, .saveResumeDataFailed:
            // Piece 2j: deliberately NOT mapped here. These two kinds need
            // the pending-request correlation and blob persistence that
            // drainAlerts performs via handleResumeDataSaved /
            // handleResumeDataFailed before the event can be honest —
            // EngineEvent.resumeDataSaved means "generated AND persisted",
            // which mapAlert alone cannot express.
            return nil
        case .fileRenameFailed:
            // ".part" naming (Enhancement, 2026-12-27): a rename the disk
            // thread could not perform. Reported — never silent — through the
            // EXISTING diagnostic channel (EngineEvent.sessionLog; the frozen
            // event set has no rename-specific case, and adding one for a
            // rare failure would grow the boundary for little gain) plus
            // stderr, matching the engine's established "no throwing channel
            // -> stderr" pattern (logPersistenceFailure / logLimitFailure).
            // The torrent keeps its current names; the rename is re-planned
            // on the torrent's NEXT EXTERNAL alert — this failure alert
            // itself does not re-trigger enforcement (drainAlerts excludes it
            // from touchedIDs), so a persistent failure logs once per
            // external trigger, never self-sustains (enforcePartNaming's
            // failure-retry rule).
            let id = alertTorrentID(alert) ?? "<unknown>"
            let message = "file rename failed for torrent \(id)"
                + " file \(alert.fileIndex): \(alert.message)"
            logPersistenceFailure(message)
            return .sessionLog(message: message)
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

    // MARK: - Resume-data alert correlation + auto-persist (piece 2j)

    /// Handles a `save_resume_data_alert`: persists the blob under the resume
    /// directory (the protocol's auto-persist promise: "per-torrent resume
    /// blobs are written as they complete"), completes the matching pending
    /// `saveResumeData()` request if there is one, and returns the event to
    /// emit.
    ///
    /// Returns nil — dropping the alert — when it carries no attributable
    /// torrent id or no blob: such an alert cannot be correlated or
    /// persisted, and any pending request fails via its bounded timeout
    /// rather than hanging (the same "never attribute to a guess" policy 2f
    /// established for id-less torrent alerts).
    ///
    /// Runs on the engine's serial queue (from drainAlerts).
    private func handleResumeDataSaved(_ alert: LTAlert) -> EngineEvent? {
        guard let id = Self.alertTorrentID(alert) else {
            Self.logPersistenceFailure(
                "save_resume_data_alert with no torrent id dropped")
            return nil
        }
        guard let blob = alert.resumeData, !blob.isEmpty else {
            // The bridge fills resumeData for every save_resume_data alert;
            // its absence here is a bridge defect, not a normal state.
            Self.logPersistenceFailure(
                "save_resume_data_alert for \(id) carried no blob")
            return nil
        }
        // Auto-persist: the blob becomes <id>.resume under the resume
        // directory, the re-add input for the next session's caller.
        var persisted = true
        if let dir = settings?.resumeDirectory {
            let url = dir.appendingPathComponent(
                LibTorrentEngine.resumeBlobFileName(id: id))
            do {
                try blob.write(to: url)
            } catch {
                persisted = false
                Self.logPersistenceFailure(
                    "resume blob for \(id) could not be written to \(url.path): \(error)")
            }
        } else {
            // No settings while the alert loop is armed — unreachable in
            // practice; treated as a persistence failure rather than a guess.
            persisted = false
        }
        // Hand the blob to the caller waiting on it, if any. Auto-persisted
        // saves (no explicit waiter) are a no-op here.
        resumeRegistry.complete(id: id, data: blob)
        if persisted {
            return .resumeDataSaved(id: id)
        }
        // The blob was generated but could not be persisted. The frozen
        // event set has no "saved but not persisted" case, so the honest
        // event is the failure one; the explicit caller still gets its blob.
        return .resumeDataFailed(
            id: id, message: "resume blob could not be written to the resume directory")
    }

    /// Handles a `save_resume_data_failed_alert`: fails the matching pending
    /// request with libtorrent's reason and emits `resumeDataFailed`. Runs on
    /// the engine's serial queue (from drainAlerts).
    private func handleResumeDataFailed(_ alert: LTAlert) -> EngineEvent? {
        guard let id = Self.alertTorrentID(alert) else {
            Self.logPersistenceFailure(
                "save_resume_data_failed_alert with no torrent id dropped")
            return nil
        }
        resumeRegistry.fail(
            id: id,
            error: LibTorrentEngineError.resumeDataGenerationFailed(
                id: id, message: alert.message))
        return .resumeDataFailed(id: id, message: alert.message)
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
                    Self.logLimitFailure("global download", reason: "no running session")
                    continuation.resume()
                    return
                }
                if !session.setGlobalDownloadLimit(bytesPerSecond ?? Self.unlimitedSessionLimit) {
                    Self.logLimitFailure("global download", reason: "bridge refused the write")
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
                    Self.logLimitFailure("global upload", reason: "no running session")
                    continuation.resume()
                    return
                }
                if !session.setGlobalUploadLimit(bytesPerSecond ?? Self.unlimitedSessionLimit) {
                    Self.logLimitFailure("global upload", reason: "bridge refused the write")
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

    /// Reports a limit failure without throwing. The protocol's
    /// `setGlobal*Limit` / `setQueueLimits` members are non-throwing, so
    /// there is no channel to report through; silence would be worse than a
    /// line on stderr. `kind` names the limit family ("global download",
    /// "global upload", "queue").
    private static func logLimitFailure(_ kind: String, reason: String) {
        FileHandle.standardError.write(
            Data("LibTorrentEngine: \(kind) limit not applied: \(reason)\n".utf8))
    }

    // MARK: Queue management (2026-12-27 queue-management enhancement)

    /// Sets the session's queue-management limits — live, no restart.
    ///
    /// The bridge posts one settings pack through libtorrent's
    /// `apply_settings`; the registered apply handler for both limits
    /// (`trigger_auto_manage`, settings_pack.cpp @ 87b77c0:270-271) re-runs
    /// the queue manager against the new values — over-limit auto-managed
    /// torrents are gracefully paused, freed slots promote queued ones.
    /// `nil` members map to -1, libtorrent's documented unlimited sentinel
    /// (settings_pack.hpp @ 87b77c0:1403) — the honest unlimited, not a
    /// clamped stand-in.
    ///
    /// Same async caveat as the global-limit setters: the write is
    /// asynchronous inside libtorrent, so this member cannot report a
    /// delayed failure (stderr instead) and readers must POLL
    /// `queueLimits()` — and any observed queue effect, which can lag the
    /// settings read-back by up to ~1 s (libtorrent defers a recalculation
    /// that ran within the last second; session_impl.cpp @ 87b77c0:
    /// 6815-6830).
    func setQueueLimits(_ limits: QueueLimits) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                guard let session = self.session else {
                    Self.logLimitFailure("queue", reason: "no running session")
                    continuation.resume()
                    return
                }
                if !session.setQueueLimitsActiveDownloads(limits.maxActiveDownloads ?? -1,
                                                          activeSeeds: limits.maxActiveSeeds ?? -1) {
                    Self.logLimitFailure("queue", reason: "bridge refused the write")
                }
                continuation.resume()
            }
        }
    }

    /// The session's current queue limits — the honest read-back after
    /// `setQueueLimits` (poll; the write is asynchronous inside libtorrent).
    ///
    /// Reads the APPLIED settings pack (`get_settings()` is a synchronous
    /// read — the bridge's -activeDownloadsLimit / -activeSeedsLimit).
    /// libtorrent encodes unlimited as any negative value
    /// (session_impl.cpp @ 87b77c0:4225-4230); every negative collapses to
    /// `nil` here, the protocol's unlimited convention. With no running
    /// session the answer is the identity value (both `nil`), the same
    /// "no fact yet" shape `globalDownloadLimit()` uses.
    func queueLimits() async -> QueueLimits {
        await withCheckedContinuation { (continuation: CheckedContinuation<QueueLimits, Never>) in
            queue.async {
                guard let session = self.session else {
                    continuation.resume(
                        returning: QueueLimits(maxActiveDownloads: nil, maxActiveSeeds: nil))
                    return
                }
                // Parenthesized CALLS, matching the house's import shape for
                // the bridge's zero-argument getters (-globalDownloadLimit()
                // is called the same way two sections above).
                let downloads = session.activeDownloadsLimit()
                let seeds = session.activeSeedsLimit()
                continuation.resume(returning: QueueLimits(
                    maxActiveDownloads: Self.appliedQueueLimit(downloads),
                    maxActiveSeeds: Self.appliedQueueLimit(seeds)))
            }
        }
    }

    /// The bridge's raw queue-limit read-back (NSNumber; nil = no running
    /// session) to the protocol's shape: any NEGATIVE is libtorrent's
    /// unlimited encoding (session_impl.cpp @ 87b77c0:4225-4230), collapsed
    /// to `nil`; a non-negative value passes through as the applied limit.
    private static func appliedQueueLimit(_ raw: NSNumber?) -> Int? {
        guard let raw else { return nil }
        let value = raw.intValue
        return value < 0 ? nil : value
    }

    // MARK: Session-state persistence (piece 2j)

    /// Force an immediate write of session state into the resume directory.
    ///
    /// The write is the same one `stop()` performs automatically: the bridge's
    /// synchronous `sessionState()` snapshot (settings + DHT state — torrents
    /// are not part of it) bencoded to `session-state.dat`.
    func saveSessionState() async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let session = self.session,
                      let dir = self.settings?.resumeDirectory else {
                    continuation.resume(
                        throwing: LibTorrentEngineError.sessionNotRunning)
                    return
                }
                guard self.writeSessionState(session, to: dir) else {
                    continuation.resume(
                        throwing: LibTorrentEngineError.sessionStateWriteFailed)
                    return
                }
                continuation.resume()
            }
        }
    }

    /// Writes the session-state snapshot to `directory`. Returns false when
    /// the bridge could not produce the snapshot or the file could not be
    /// written; the reason is reported on stderr by the callers.
    private func writeSessionState(_ session: LTSession, to directory: URL) -> Bool {
        guard let state = session.sessionState() else { return false }
        let url = directory.appendingPathComponent(LibTorrentEngine.sessionStateFileName)
        do {
            try state.write(to: url)
            return true
        } catch {
            Self.logPersistenceFailure(
                "session state could not be written to \(url.path): \(error)")
            return false
        }
    }

    /// Reports a persistence failure without a throwing channel (the
    /// protocol's `stop()` and the auto-persist paths are non-throwing).
    /// Silence would be worse than a line on stderr.
    private static func logPersistenceFailure(_ message: String) {
        FileHandle.standardError.write(
            Data("LibTorrentEngine: \(message)\n".utf8))
    }
}