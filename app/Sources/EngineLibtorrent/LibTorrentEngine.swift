import Foundation

// LibTorrent engine — the only Swift code permitted to touch the Obj-C++
// bridge. All bridge access happens on ONE serial queue; the 200 ms
// alert-popping loop is cancelled while nothing needs attention and re-armed
// by every state-affecting mutation. `engineInfo` / `capabilities` resolve
// stateless bridge facts once at init.

// MARK: - Errors

/// `LibTorrentEngine`-level errors. Deliberately NOT part of the protocol
/// surface — protocol callers only ever see `Error`.
enum LibTorrentEngineError: Error {
    /// `start(settings:)` called while a session is already running.
    case alreadyRunning
    /// The bridge reported session construction failure (reason on stderr).
    case sessionStartFailed
    case notImplemented(member: String)
    case sessionNotRunning
    case addFailed
    case torrentNotFound(id: TorrentID)
    /// The bridge refused to remove a torrent the engine believed existed.
    case removalFailed(id: TorrentID)
    case statusFailed(id: TorrentID)
    /// Query failed: torrent removed, no metadata yet, or the bridge refused.
    case fileQueryFailed(id: TorrentID)
    case prioritiesQueryFailed(id: TorrentID)
    /// `setFileSelection(indices:enabled:)` was given an index outside
    /// `[0, fileCount)`.
    case invalidFileIndex(id: TorrentID, index: Int)
    case fileSelectionFailed(id: TorrentID)
    case pieceQueryFailed(id: TorrentID)
    /// Query failed. An EMPTY result is NOT a failure — it is the honest
    /// "engine is not tracking availability" answer.
    case pieceAvailabilityQueryFailed(id: TorrentID)
    /// Query failed. An EMPTY peer list is not a failure — it is the normal
    /// state for a torrent that cannot announce.
    case peerQueryFailed(id: TorrentID)
    /// Query failed. An EMPTY tracker list is not a failure — it is the
    /// honest answer for a torrent with no announce URL.
    case trackerQueryFailed(id: TorrentID)
    /// The protocol's `setGlobal*Limit` members are NOT throwing, so this is
    /// recorded on stderr rather than surfaced.
    case globalLimitFailed(kind: String)
    case limitChangeFailed(id: TorrentID, kind: String)
    case limitQueryFailed(id: TorrentID, kind: String)
    case pauseFailed(id: TorrentID)
    case resumeFailed(id: TorrentID)
    case queueOperationFailed(id: TorrentID, operation: String)
    /// `setQueuePosition(_:)` was given a negative position.
    case invalidQueuePosition(id: TorrentID, position: Int)
    case resumeDataRequestFailed(id: TorrentID)
    /// libtorrent posts one alert per request, so two concurrent requests
    /// for the same torrent could not be correlated unambiguously.
    case resumeDataAlreadyPending(id: TorrentID)
    /// A request that silently never resolves is worse than one that errors,
    /// so a bounded timer fails it rather than letting the caller hang.
    case resumeDataTimedOut(id: TorrentID)
    /// `message` is libtorrent's reason from `save_resume_data_failed_alert`;
    /// the same reason is also surfaced as `EngineEvent.resumeDataFailed`.
    case resumeDataGenerationFailed(id: TorrentID, message: String)
    /// No further alert can arrive after session teardown, so the request is
    /// failed rather than hung.
    case resumeDataSessionStopped(id: TorrentID)
    /// Thrown by the explicit `saveSessionState()`; `stop()` is non-throwing
    /// and logs its own write failures to stderr instead.
    case sessionStateWriteFailed
}

// MARK: - Pending resume-data requests

/// Correlates in-flight `save_resume_data` requests with the alerts that
/// answer them. `torrent_handle::save_resume_data()` is ASYNCHRONOUS and
/// `EngineEvent.resumeDataSaved(id:)` carries no blob, so pending
/// continuations are keyed by TorrentID and drained from `drainAlerts`.
///
/// Every registration schedules a bounded timeout on the engine's serial
/// queue; a per-request token guards against a stale timer failing a NEWER
/// request that replaced this one.
///
/// Thread-safety: every call happens on the engine's serial queue; the lock
/// is belt-and-braces.
final class ResumeRequestRegistry: @unchecked Sendable {

    private struct Pending {
        let continuation: CheckedContinuation<Data, Error>
        let token: UUID
    }

    /// The engine's serial queue — expiry timers fire on it.
    private let queue: DispatchQueue
    /// Bounded window for one request. libtorrent answers a well-formed
    /// request in well under a second; the bound makes a missing or
    /// misattributed alert fail the request instead of hanging the caller.
    private let timeout: TimeInterval

    private let lock = NSLock()
    private var pending: [TorrentID: Pending] = [:]

    /// Whether any request is in flight — the alert-loop gate keeps the loop
    /// armed while one is pending, because its completing alert can ONLY be
    /// drained by the loop (the attention set may be empty exactly when this
    /// matters, e.g. the quit path's blob saves for held/paused torrents).
    var hasPending: Bool {
        lock.lock(); defer { lock.unlock() }
        return !pending.isEmpty
    }

    init(queue: DispatchQueue, timeout: TimeInterval = 10) {
        self.queue = queue
        self.timeout = timeout
    }

    /// Registers a pending request. Throws `resumeDataAlreadyPending` when
    /// one is already in flight for `id` (see that case's doc).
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
    /// when none is pending — auto-persisted saves still get their blob
    /// persisted and event emitted by the caller.
    func complete(id: TorrentID, data: Data) {
        lock.lock()
        let entry = pending.removeValue(forKey: id)
        lock.unlock()
        entry?.continuation.resume(returning: data)
    }

    func fail(id: TorrentID, error: Error) {
        lock.lock()
        let entry = pending.removeValue(forKey: id)
        lock.unlock()
        entry?.continuation.resume(throwing: error)
    }

    /// Fails every pending request. Called from `stop()`: after teardown no
    /// further alert can arrive, so a pending request could never be answered.
    func cancelAll(_ errorFor: (TorrentID) -> Error) {
        lock.lock()
        let entries = pending
        pending = [:]
        lock.unlock()
        for (id, entry) in entries {
            entry.continuation.resume(throwing: errorFor(id))
        }
    }

    /// Fails the request only if it is still the one pending for `id` (the
    /// token check) — a completed, failed, or replaced request must not be
    /// touched.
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

    // Every LTSession call happens on this serial queue.
    private let queue = DispatchQueue(label: "engine.libtorrent.serial")

    // Queue-confined state: every read and write happens inside a
    // `queue.async` block, so the serial queue is the only synchronization
    // needed; the class is `@unchecked Sendable` on that basis.
    private var session: LTSession?
    private var settings: SessionSettings?
    private var eventHandler: EngineEventHandler?
    private var torrents: [TorrentID: LibTorrentTorrent] = [:]
    // The alert-popping timer. Armed in start(), cancelled in stop() — and
    // cancelled by the idle gate whenever nothing needs attention and no
    // resume-data request is pending.
    private var alertTimer: DispatchSourceTimer?

    // Idle-CPU gating: the torrents the alert loop must keep running FOR.
    // Queue-confined. CONSERVATIVE BY DESIGN (over-approximates "active" — a
    // stale `true` costs CPU, a stale `false` would STARVE the loop, so every
    // uncertain path inserts). Removal happens ONLY on a positive
    // definitely-idle observation (paused && not auto-managed — the held
    // shape libtorrent's queue manager never touches) or removal of the
    // torrent — never on a guess. The set emptying (with no pending resume
    // request) is what cancels the timer; `wakeAlertLoop()` re-arms it from
    // every mutation. A bare pause() on an auto-managed torrent reads
    // .queued and MUST stay watched: the queue manager may start it with no
    // user action, and that promotion arrives as an alert this loop must
    // drain.
    private var needsAttention: Set<TorrentID> = []

    /// The alert-loop cadence in seconds. Exposed for the unit pin
    /// `testAlertDrainIntervalIs200Milliseconds`; reading the static never
    /// touches the bridge, so tests need no session.
    static let alertTimerInterval: TimeInterval = 0.2

    /// Ids whose attention-set membership was seeded by a MUTATION or an add
    /// (not by an alert), with the number of re-probes still allowed.
    /// libtorrent's mutators are ASYNCHRONOUS, so a status probe taken right
    /// after the bridge call can read the PRE-mutation state. Each drain
    /// re-probes these ids: definite idle -> drop; definite active -> keep;
    /// the ambiguous queued read -> re-probe up to `staleProbeBudget`
    /// drains, then resolve to KEEP (queue-manager-eligible; the
    /// conservative, never-starving direction).
    private var staleProbes: [TorrentID: Int] = [:]

    /// How many drains a stale probe may take on the ambiguous queued read
    /// before resolving to KEEP (10 x 200 ms = 2 s — comfortably longer than
    /// libtorrent's async mutator latency, bounded so a genuinely queued
    /// torrent costs at most 10 extra single-torrent probes).
    private static let staleProbeBudget = 10

    /// Mutation hook handed to every `LibTorrentTorrent` this engine creates
    /// (idle-CPU gating): the handle calls it ON THE ENGINE'S SERIAL QUEUE
    /// after a state-affecting bridge mutation. The second parameter marks
    /// whether the mutation makes the torrent worth watching; `saveResumeData`
    /// passes false — the pending request holds the gate via
    /// `ResumeRequestRegistry.hasPending`. Captures the engine WEAKLY (the
    /// engine owns the handles, so a strong capture would be a retain cycle).
    private func makeMutationHook() -> @Sendable (TorrentID, Bool) -> Void {
        { [weak self] id, marksAttention in
            self?.noteTorrentMutation(id, marksAttention: marksAttention)
        }
    }

    // Correlates save_resume_data alerts with the pending saveResumeData()
    // requests they answer (see ResumeRequestRegistry). Shared with every
    // LibTorrentTorrent handle this engine creates.
    private let resumeRegistry: ResumeRequestRegistry

    // Persistence layout, under SessionSettings.resumeDirectory. The
    // `resume` selftest asserts on these names, so they are the single
    // source of truth.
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
        // engineVersion()/capabilities() are class-level facts about the
        // linked libtorrent — they touch no session state, so resolving them
        // here (off-queue) is safe.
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
        // Expiry timers fire on the same serial queue that owns every other
        // bridge access.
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
                // The protocol says the engine creates the resume directory
                // when absent, and start() throws on an unusable path.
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
                // Torrents are NOT part of session state (libtorrent
                // documents that they must be restored separately), so a
                // reload starts with zero live torrents; the per-torrent
                // blobs in the same directory are the inputs for re-adding.
                let stateURL = settings.resumeDirectory
                    .appendingPathComponent(LibTorrentEngine.sessionStateFileName)
                let stateData = try? Data(contentsOf: stateURL)
                // nil -> -1 for the queuing limits — libtorrent's documented
                // UNLIMITED sentinel. listenPort's -1 is different: the
                // bridge's "unspecified" sentinel, meaning let libtorrent
                // choose an ephemeral port.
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
                self.armAlertTimer()
                continuation.resume()
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                // Persist session state BEFORE teardown. stop() is
                // non-throwing, so a write failure is logged to stderr.
                if let session = self.session, let dir = self.settings?.resumeDirectory {
                    if !self.writeSessionState(session, to: dir) {
                        Self.logPersistenceFailure(
                            "session state could not be written to \(dir.path)")
                    }
                }
                // Requests in flight can never be answered once the session
                // goes away — fail them rather than hang the callers.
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
                // Torrents are NOT restored from session state (libtorrent
                // excludes them); the protocol's "torrents are not removed"
                // refers to on-disk data and the per-torrent resume blobs,
                // which the next session re-adds from.
                self.torrents = [:]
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
                // The alert loop maps bridge alerts onto EngineEvent values
                // and delivers them on @MainActor.
                self.eventHandler = handler
                continuation.resume()
            }
        }
    }

    // MARK: Adding & removing

    func addTorrent(data: Data, options: TorrentAddOptions) async throws -> TorrentID {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<TorrentID, Error>) in
            queue.async {
                guard let session = self.session else {
                    continuation.resume(throwing: LibTorrentEngineError.sessionNotRunning)
                    return
                }
                // nil = the bridge reported failure (reason on stderr).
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
                // ".part" naming — ADD-TIME pass: reconcile the file names
                // SYNCHRONOUSLY here, not only on the add_torrent_alert's
                // drain. A paused add is auto-managed by default, and
                // libtorrent's auto manager can complete a born-complete
                // torrent before the first drain ever runs — and the drain's
                // pass is keyed on incomplete, so it would plan NOTHING and
                // the files would stay under their canonical names. (A magnet
                // is a no-op here until metadata_received_alert re-triggers
                // the drain pass.) Idempotent: the drain pass re-plans from
                // CURRENT names and finds nothing left to do.
                self.enforcePartNaming(id)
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
                // Same add-time ".part" pass as addTorrent — a no-op for a
                // metadata-less magnet (the pass's hasMetadata guard);
                // metadata_received_alert re-triggers the drain pass when
                // the names appear.
                self.enforcePartNaming(id)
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
                // Drop from the attention set. No wake: nothing new needs
                // draining — removing the last watched torrent lets the loop
                // cancel itself at the next drain.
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

    // MARK: - Alerts + event loop

    /// Arms the alert-popping timer on the engine's serial queue. Must be
    /// called on `queue`. Arms unconditionally: the FIRST drain evaluates the
    /// idle gate and cancels the timer again when nothing needs it — one
    /// wasted tick per session start is the deliberate price of never
    /// having to guess at arm time.
    private func armAlertTimer() {
        stopAlertTimer()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = Self.alertTimerInterval
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            self?.drainAlerts()
        }
        timer.resume()
        alertTimer = timer
    }

    /// Re-arms a CANCELLED alert loop from a mutation. Must be called on
    /// `queue`. Arms ONLY when no timer exists — re-arming on every mutation
    /// would push the deadline forward and starve the drain under a burst.
    /// A no-op when the session is not running.
    private func wakeAlertLoop() {
        guard session != nil, alertTimer == nil else { return }
        armAlertTimer()
    }

    /// The idle gate, called at the END of every drain: cancels the timer
    /// when NOTHING needs it — no watched torrent AND no pending resume-data
    /// request — so an idle library costs zero timer wake-ups. Every
    /// cancellation has a wake path back (`wakeAlertLoop`).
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
    /// torrent, then wakes the loop. Must be called on `queue` (from the add
    /// paths). The set is then maintained by alerts and mutations, never by
    /// per-tick probes.
    private func noteAddedTorrent(_ id: TorrentID) {
        if let status = session?.status(forTorrent: id),
           // Definitively idle = paused AND not auto-managed (the held
           // shape): libtorrent's queue manager never starts such a torrent.
           // Everything else is watched, with a bounded stale re-probe (the
           // add's flag state can still be in flux; see `staleProbes`).
           !(status.paused && !status.autoManaged) {
            needsAttention.insert(id)
            staleProbes[id] = Self.staleProbeBudget
        }
        wakeAlertLoop()
    }

    /// The mutation hook's engine side (idle-CPU gating). Must be called on
    /// `queue`. Inserts the torrent into the attention set when the mutation
    /// can start/stop/complete work, then wakes the loop — this is what
    /// makes a paused-only library converge (any mutation re-arms the drain,
    /// whose alerts re-maintain the set and re-deliver events to the UI).
    private func noteTorrentMutation(_ id: TorrentID, marksAttention: Bool) {
        if marksAttention, torrents[id] != nil {
            needsAttention.insert(id)
            // Bounded stale re-probe: the mutation is asynchronous inside
            // libtorrent, so this insert may rest on a pre-mutation read —
            // the drains re-probe until the state is definite (see
            // `staleProbes`).
            staleProbes[id] = Self.staleProbeBudget
        }
        wakeAlertLoop()
    }

    /// One round of the stale probes (idle-CPU gating). Must be called on
    /// `queue` (from drainAlerts). Resolves each pending id per the
    /// `staleProbes` doc. A vanished torrent's probe is dropped (covers a
    /// removal racing the probe; removeTorrent handles the normal path).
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
                needsAttention.remove(id)
                resolved.append(id)
            } else if !status.paused {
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
    /// Runs on the engine's serial queue. WHILE ARMED, alerts are popped
    /// whether or not a handler is registered: libtorrent's alert queue is
    /// bounded and drops alerts when it overflows, so draining keeps it
    /// bounded; with no handler the mapped events are discarded. A disarmed
    /// loop cannot strand alerts: every cancellation has a wake path
    /// (`wakeAlertLoop`), and whatever arrives meanwhile is popped at the
    /// next wake.
    private func drainAlerts() {
        guard let session = session else { return }
        // The bridge copies every fact out of each alert *within* the pop —
        // libtorrent's alert objects stay valid only until the next pop — so
        // the LTAlerts below outlive the call safely.
        let alerts = session.popAlerts()
        guard !alerts.isEmpty else {
            // An EMPTY pop still resolves the stale probes and evaluates the
            // gate: the attention set can empty without an alert, and a
            // quiet post-mutation library is exactly the state where the
            // cancellation has to get its chance to run.
            resolveStaleProbes()
            reevaluateAlertGate()
            return
        }
        var events: [EngineEvent] = []
        events.reserveCapacity(alerts.count)
        // ".part" naming: the torrents this pop touched — deduped, because
        // several alerts for one torrent routinely share a pop and the
        // naming pass is idempotent but not free.
        //
        // EXCLUSION — fileRenameFailed does NOT mark its torrent touched:
        // those alerts all originate from THIS app's own enforcement attempt,
        // so including the kind would make each failed rename re-trigger the
        // pass in the very drain that produced it — a self-sustaining ~5 Hz
        // retry loop for as long as the condition holds (e.g. permission
        // denied). ANY OTHER alert for the torrent re-plans the rename from
        // CURRENT names, so a transient failure re-applies on the next
        // external trigger and a persistent failure logs once per external
        // trigger, never self-sustaining.
        var touchedIDs: Set<TorrentID> = []
        for alert in alerts {
            let id = Self.alertTorrentID(alert)
            if let id, torrents[id] != nil, alert.kind != .fileRenameFailed {
                touchedIDs.insert(id)
            }
            // Idle-CPU gating: maintain the attention set from the alerts
            // themselves. stateChanged / torrentFinished: libtorrent's state_t
            // carries NO paused case, so such an alert IS active work —
            // insert (also covers a queue-manager promotion with no user
            // action). torrentPaused: the one alert that can mean
            // "definitively idle" — but only on a POSITIVE probe (paused &&
            // not auto-managed); a bare pause() on an auto-managed torrent
            // reads .queued and MUST stay watched, because the queue manager
            // may promote it later and that promotion's alert can only be
            // drained by this loop.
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
            // The resume-data kinds are handled here rather than by mapAlert:
            // the blob must be correlated and persisted BEFORE the event is
            // emitted, because resumeDataSaved means "generated AND
            // persisted".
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
        // Resolve the mutation-seeded stale probes BEFORE the gate evaluates
        // — a probe that resolves to definitely-idle is what lets an
        // otherwise-idle library cancel the timer.
        resolveStaleProbes()
        // ".part" naming pass: alert-driven, NOT polled — every state
        // transition posts state_changed_alert, and a magnet always posts
        // metadata_received_alert. A fresh add ALSO runs the pass
        // synchronously in its add path (see addTorrent/addMagnet); this
        // drain is the backstop and the re-trigger for later transitions.
        // No periodic sweep means no idle CPU cost.
        for id in touchedIDs {
            enforcePartNaming(id)
        }
        reevaluateAlertGate()
        guard !events.isEmpty, let handler = eventHandler else { return }
        // One Task per pop keeps the events of a single pop in order.
        Task { @MainActor in
            for event in events {
                handler(event)
            }
        }
    }

    // MARK: - ".part" partial-file naming

    /// Reconciles one torrent's file names against the ".part" naming rule
    /// (PartFileNaming holds the rule and the completion predicate). Runs on
    /// the engine's serial queue from TWO callers: the ADD paths
    /// (synchronously, right after registration) and drainAlerts (the
    /// alert-driven backstop / re-trigger).
    ///
    /// IDEMPOTENT by construction: the plan is computed from the CURRENT
    /// names libtorrent reports (which survive restarts through the resume
    /// data's "mapped_files"), so re-running on an already-correct state
    /// plans nothing.
    ///
    /// Failure honesty: a rename the bridge refuses (a programming error
    /// here) is logged to stderr; a disk-thread failure arrives as
    /// file_rename_failed_alert, is reported as EngineEvent.sessionLog AND
    /// stderr, and is re-planned on the torrent's NEXT EXTERNAL alert — the
    /// failure alert itself deliberately does NOT re-trigger this pass (see
    /// drainAlerts' exclusion), so a persistently failing rename logs once
    /// per external trigger instead of retrying ~5 times a second forever.
    /// The torrent keeps downloading under its current names until the
    /// rename succeeds; only the on-disk name is at stake.
    private func enforcePartNaming(_ id: TorrentID) {
        guard let session = session else { return }
        // Metadata-less magnet: no file names yet — nothing to reconcile
        // (metadata_received_alert re-triggers this pass).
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

    /// Maps a raw bridge alert onto an EngineEvent, or nil when the alert
    /// carries no event. All interpretation lives here (Swift); the Obj-C++
    /// bridge only reports which alert it was and copies out the raw facts.
    private static func mapAlert(_ alert: LTAlert) -> EngineEvent? {
        switch alert.kind {
        case .addTorrent:
            // add_torrent_alert is posted for EVERY add attempt, successful
            // or not; a non-empty message is libtorrent's add error, and a
            // failed add must not be reported as EngineEvent.torrentAdded.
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
            return .stateChanged(id: torrentID, state: .paused)
        case .torrentResumed:
            // Deliberately NO event: torrent_resumed_alert carries no
            // resulting state, and inventing one would be a guess. Real
            // transitions arrive via state_changed_alert.
            return nil
        case .saveResumeData, .saveResumeDataFailed:
            // Deliberately NOT mapped here: these kinds need the
            // pending-request correlation and blob persistence that
            // drainAlerts performs first — resumeDataSaved means "generated
            // AND persisted", which mapAlert alone cannot express.
            return nil
        case .fileRenameFailed:
            // A rename the disk thread could not perform — reported through
            // EngineEvent.sessionLog (the event set has no rename-specific
            // case) plus stderr. The torrent keeps its current names; the
            // rename is re-planned on the torrent's NEXT EXTERNAL alert —
            // this failure alert itself does not re-trigger enforcement, so
            // a persistent failure logs once per external trigger.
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
            // LTAlertKind is an NS_ENUM imported from Obj-C, so Swift treats
            // it as possibly carrying unknown values. Dropping an
            // unrecognised kind is the honest behaviour: the bridge only ever
            // emits the cases above.
            return nil
        }
    }

    /// The torrent an alert is attributable to, or nil when it carries no id.
    /// libtorrent warns that a torrent alert's handle "may be invalid" by the
    /// time it is received — dropping such an alert beats attributing it to
    /// a guessed torrent.
    private static func alertTorrentID(_ alert: LTAlert) -> TorrentID? {
        alert.torrentID.isEmpty ? nil : alert.torrentID
    }

    // MARK: - Resume-data alert correlation + auto-persist

    /// Handles a `save_resume_data_alert`: persists the blob under the resume
    /// directory (the protocol's auto-persist promise), completes the matching
    /// pending `saveResumeData()` request if there is one, and returns the
    /// event to emit. Runs on the engine's serial queue (from drainAlerts).
    ///
    /// Returns nil — dropping the alert — when it carries no attributable
    /// torrent id or no blob: it cannot be correlated or persisted, and any
    /// pending request fails via its bounded timeout rather than hanging.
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
        resumeRegistry.complete(id: id, data: blob)
        if persisted {
            return .resumeDataSaved(id: id)
        }
        // The event set has no "saved but not persisted" case, so the honest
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

    // MARK: Global speed limits

    /// libtorrent's documented "unlimited" value for a session rate-limit
    /// setting (settings_pack.hpp): **0, not -1**. Sending -1 here would
    /// install a nonsensical negative throttle instead of removing one.
    private static let unlimitedSessionLimit = 0

    /// Sets the session-wide download limit. `nil` removes it.
    ///
    /// The write is asynchronous inside libtorrent, so the protocol's
    /// non-throwing setter cannot report a delayed failure — the bridge
    /// prints the reason on stderr instead. Readers must poll:
    /// `globalDownloadLimit()` can legitimately return the previous value
    /// for a short while after this returns.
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

    /// The session-wide download limit, or `nil` when unlimited. libtorrent
    /// reports 0 for "unlimited", and the protocol cannot express a 0-byte
    /// limit, so any non-positive value reads as `nil`.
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

    /// Reports a limit failure without throwing: the protocol's
    /// `setGlobal*Limit` / `setQueueLimits` members are non-throwing, so
    /// stderr is the only channel. `kind` names the limit family.
    private static func logLimitFailure(_ kind: String, reason: String) {
        FileHandle.standardError.write(
            Data("LibTorrentEngine: \(kind) limit not applied: \(reason)\n".utf8))
    }

    // MARK: Queue management

    /// Sets the session's queue-management limits — live, no restart.
    /// libtorrent re-runs the queue manager against the new values:
    /// over-limit auto-managed torrents are gracefully paused, freed slots
    /// promote queued ones. `nil` members map to -1, libtorrent's documented
    /// unlimited sentinel.
    ///
    /// Same async caveat as the global-limit setters: readers must POLL
    /// `queueLimits()`, and any observed queue effect can lag the settings
    /// read-back by up to ~1 s (libtorrent defers a recalculation that ran
    /// within the last second).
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
    /// Reads the APPLIED settings pack. libtorrent encodes unlimited as any
    /// negative value; every negative collapses to `nil` here. With no
    /// running session the answer is the identity value (both `nil`).
    func queueLimits() async -> QueueLimits {
        await withCheckedContinuation { (continuation: CheckedContinuation<QueueLimits, Never>) in
            queue.async {
                guard let session = self.session else {
                    continuation.resume(
                        returning: QueueLimits(maxActiveDownloads: nil, maxActiveSeeds: nil))
                    return
                }
                let downloads = session.activeDownloadsLimit()
                let seeds = session.activeSeedsLimit()
                continuation.resume(returning: QueueLimits(
                    maxActiveDownloads: Self.appliedQueueLimit(downloads),
                    maxActiveSeeds: Self.appliedQueueLimit(seeds)))
            }
        }
    }

    /// The bridge's raw queue-limit read-back (nil = no running session):
    /// any NEGATIVE is libtorrent's unlimited encoding, collapsed to `nil`;
    /// a non-negative value passes through as the applied limit.
    private static func appliedQueueLimit(_ raw: NSNumber?) -> Int? {
        guard let raw else { return nil }
        let value = raw.intValue
        return value < 0 ? nil : value
    }

    // MARK: Session-state persistence

    /// Force an immediate write of session state into the resume directory —
    /// the same write `stop()` performs automatically: the bridge's
    /// synchronous `sessionState()` snapshot (settings + DHT state; torrents
    /// are not part of it).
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

    /// Reports a persistence failure without a throwing channel (`stop()`
    /// and the auto-persist paths are non-throwing). Silence would be worse
    /// than a line on stderr.
    private static func logPersistenceFailure(_ message: String) {
        FileHandle.standardError.write(
            Data("LibTorrentEngine: \(message)\n".utf8))
    }
}