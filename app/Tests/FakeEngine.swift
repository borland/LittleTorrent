import Foundation
@testable import LittleTorrent

// In-memory test doubles for the TorrentEngine / Torrent protocols (Engine/
// was frozen at c66f74f; the ONE addition the user authorized against the
// freeze — `pieceAvailability()`, availability-grid redux 2026-12-26 — is
// implemented here too. The doubles implement the protocol as it stands;
// they never extend it). XCTest migration task, 2026-12-24: the unit tests
// drive the pure app-layer logic (view model, scripting executor, AE codec)
// against these doubles — no libtorrent, no bridge, no window. The
// integration-style scenarios that drive the REAL LibTorrentEngine stay in
// the LT_SELFTEST harness (decisions.md "Test strategy split").
//
// Boundary discipline (2a-Q1(a)): like all app-layer code, these never name
// a bridge type — they implement the pure-Swift Engine/ protocols only.

// MARK: - Error the doubles throw on command

/// Distinct error values the doubles can throw, so a test can assert the
/// error SURFACED UNTOUCHED (the view model/executor never wrap or name
/// engine-implementation errors — boundary discipline).
enum FakeEngineError: Error {
    case addRejected
    case removeRejected
    case statusThrew
    /// saveResumeData()' throw switch (2026-12-27 pause/stop fix): the
    /// stop-refuses-on-save-failure leg — a failed blob save must remove
    /// NOTHING (the refuse rule), and the error surfaces untouched
    /// (boundary discipline).
    case resumeSaveFailed
    /// files()' throw switch — the Properties requirement's no-metadata /
    /// query-failure case (the real bridge returns nil and the engine
    /// throws; TorrentPropertiesModel publishes nil files).
    case filesThrew
    /// pieceStatus()' throw switch — same shape as filesThrew.
    case pieceStatusThrew
    /// pieceAvailability()' throw switch — same shape as filesThrew
    /// (availability-grid redux, 2026-12-26).
    case pieceAvailabilityThrew
}

// MARK: - Suspension gate (refresh-race repro seam)

/// A one-shot suspension seam for the refresh-race reproduction tests
/// (2026-12-27 intermittent "vanished magnet" bug): `wait()` suspends the
/// caller until `release()`; calls made AFTER release return immediately,
/// so a gated call site (a torrent's `status()`, the engine's
/// `torrents()`) suspends exactly the interleaving a test wants and every
/// later call — including the next refresh pass — passes through.
/// `hasEntered` is the test's bounded-poll signal that the seam was
/// reached (same poll shape as the wake-up/timer tests).
final class SuspensionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var enteredCount = 0

    /// True once at least one `wait()` caller has entered.
    var hasEntered: Bool {
        lock.lock(); defer { lock.unlock() }
        return enteredCount > 0
    }

    /// Suspend until `release()`. Post-release calls return immediately.
    func wait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            enteredCount += 1
            if released {
                lock.unlock()
                cont.resume()
            } else {
                waiters.append(cont)
                lock.unlock()
            }
        }
    }

    /// Release every suspended (and all future) waiter. Idempotent.
    func release() {
        lock.lock()
        released = true
        let pending = waiters
        waiters = []
        lock.unlock()
        for cont in pending { cont.resume() }
    }
}

// MARK: - Status factory

/// A `TorrentStatus` with inert defaults for the fields the app layer does
/// not read; `name`/`progress`/`state` are the fields the view model maps
/// onto rows, and the rate/peer fields (column-headers requirement) join
/// them as configurable inputs — the defaults stay 0 so every pre-existing
/// call site keeps compiling and asserting the zero states.
func makeFakeStatus(
    name: String = "",
    progress: Double = 0.0,
    state: TorrentState = .queued,
    downloadRate: Int = 0,
    uploadRate: Int = 0,
    peerCount: Int = 0,
    seedCount: Int = 0,
    // Configurable since "Open Containing Folder" (2026-12-27): the
    // refresh pass re-reads the row's save path from the status, and the
    // wiring test needs a value distinct from the default.
    savePath: URL = URL(fileURLWithPath: "/tmp"),
    // Configurable since the 2026-12-27 pause/stop fix: the paused shape
    // libtorrent actually produces is paused && NOT auto-managed (a paused
    // AUTO-managed torrent reads .queued instead — LibTorrentTorrent.
    // mapStatus), so the held-row tests need to build the honest shape.
    autoManaged: Bool = true
) -> TorrentStatus {
    TorrentStatus(
        name: name,
        progress: progress,
        downloadRate: downloadRate,
        uploadRate: uploadRate,
        state: state,
        totalSize: 0,
        wantedSize: 0,
        savePath: savePath,
        peerCount: peerCount,
        seedCount: seedCount,
        etaSeconds: nil,
        availability: 0.0,
        queuePosition: 0,
        autoManaged: autoManaged,
        hasMetadata: !name.isEmpty
    )
}

// MARK: - FakeTorrent

/// A `Torrent` double: a configurable status snapshot, a status-throw
/// switch, and a recorded call log (the ORDER of pause/setAutoManage calls
/// is what `testPauseAppliesSetAutoManageFalseThenPause` proves — the
/// 2i/3c ordering, now Pause's after the 2026-12-27 pause/stop fix; the
/// saveResumeData leg of stop is proven by
/// `testStopSavesResumeDataThenRemovesFromEngine` + the refuse/keep
/// failure pair). The Properties requirement (2026-12-26) added
/// configurable files()/pieceStatus() values + throw switches + call
/// counts (TorrentPropertiesModel's per-pass queries). Everything the app
/// layer never calls is an inert stub.
final class FakeTorrent: Torrent, @unchecked Sendable {
    let id: TorrentID

    private let lock = NSLock()
    private var storedStatus: TorrentStatus
    private var storedStatusError: Error?
    private var storedCalls: [String] = []

    init(id: TorrentID, status: TorrentStatus) {
        self.id = id
        self.storedStatus = status
    }

    // MARK: Test control surface

    /// Replaces the status snapshot subsequent `status()` calls return.
    func setStatus(_ status: TorrentStatus) {
        lock.lock(); storedStatus = status; lock.unlock()
    }

    /// Makes `status()` throw (the removal-racing-a-refresh case: a status
    /// throw on a torrent still in the session snapshot leaves the row
    /// unchanged — TorrentListViewModel.refreshStatuses' documented behavior).
    func setStatusError(_ error: Error?) {
        lock.lock(); storedStatusError = error; lock.unlock()
    }

    // The refresh-race repro seam (2026-12-27 vanished-magnet bug): an
    // optional gate awaited at the TOP of status(). Armed, the first
    // status() call suspends the caller (a refresh pass mid-flight) until
    // the gate is released — the test interleaves an add or a remove in
    // that window. One-shot by the gate's own semantics: released gates
    // pass every later call through. nil (the default) = the pre-seam
    // behavior, byte-for-byte.
    private var storedStatusGate: SuspensionGate?

    /// Arms (or disarms, nil) the status() suspension gate.
    func setStatusGate(_ gate: SuspensionGate?) {
        lock.lock(); storedStatusGate = gate; lock.unlock()
    }

    /// Synchronous snapshot seam for the status gate (the NSLock-in-async
    /// discipline this file already follows: lock sections live in
    /// synchronous helpers).
    private func takeStatusGate() -> SuspensionGate? {
        lock.lock(); defer { lock.unlock() }
        return storedStatusGate
    }

    /// The recorded calls, in order.
    var recordedCalls: [String] {
        lock.lock(); defer { lock.unlock() }
        return storedCalls
    }

    private func record(_ call: String) {
        lock.lock(); storedCalls.append(call); lock.unlock()
    }

    // MARK: Torrent protocol

    func status() async throws -> TorrentStatus {
        // Race-repro seam: a gated status() suspends HERE — before reading
        // the status — so the test controls exactly when the refresh pass
        // resumes. See the storedStatusGate doc.
        if let gate = takeStatusGate() { await gate.wait() }
        lock.lock()
        let error = storedStatusError
        let status = storedStatus
        lock.unlock()
        if let error { throw error }
        return status
    }

    func pause() async throws { record("pause") }
    func resume() async throws { record("resume") }
    func setAutoManage(_ enabled: Bool) async throws { record("setAutoManage(\(enabled))") }

    // The resume-data save is RECORDED (quit/restart persistence
    // requirement): persistTorrentStates must request it for every torrent,
    // and the tests assert the call happened. The returned blob is
    // configurable (default empty) so restore-side tests can seed one.
    private var storedResumeBlob = Data()
    private var storedResumeBlobError: Error?

    /// The blob `saveResumeData()` returns (default: empty).
    func setResumeBlob(_ data: Data) {
        lock.lock(); storedResumeBlob = data; lock.unlock()
    }

    /// Makes `saveResumeData()` throw (the failed-save degradation path).
    func setResumeBlobError(_ error: Error?) {
        lock.lock(); storedResumeBlobError = error; lock.unlock()
    }

    func saveResumeData() async throws -> Data {
        record("saveResumeData")
        lock.lock()
        let error = storedResumeBlobError
        let blob = storedResumeBlob
        lock.unlock()
        if let error { throw error }
        return blob
    }

    // files(), pieceStatus() and pieceAvailability() are NO LONGER inert:
    // the Properties sub-window's model (TorrentPropertiesModel) calls all
    // three on every refresh pass. Configurable values + throw switches
    // (the no-metadata case: the real bridge returns nil and the engine
    // throws) + call counts (the plumbing proof). saveResumeData was the
    // previous sole recorded exception (quit/restart persistence); these
    // joined it for the Properties requirement (availability-grid redux
    // added the third).
    //
    // The rest of the frozen protocol: the app layer never calls these —
    // inert stubs, deliberately NOT recorded (a call here would be a view
    // model reaching beyond its contract).

    private var storedFiles: [TorrentFile] = []
    private var storedFilesError: Error?
    private var storedFilesCallCount = 0
    private var storedPieceStatus = TorrentPieceStatus(
        pieceCount: 0, pieceLength: 0, havePieces: [])
    private var storedPieceStatusError: Error?
    private var storedPieceStatusCallCount = 0
    // pieceAvailability() (availability-grid redux, 2026-12-26): the
    // Properties model calls it on every refresh pass, so it joins
    // files()/pieceStatus() as configurable + recorded. Default EMPTY —
    // the real engine's honest "not tracked" answer.
    private var storedAvailability: [Int] = []
    private var storedAvailabilityError: Error?
    private var storedAvailabilityCallCount = 0

    /// The file list `files()` returns (default: empty — the inert-stub
    /// behavior the pre-Properties tests relied on).
    func setFiles(_ files: [TorrentFile]) {
        lock.lock(); storedFiles = files; lock.unlock()
    }

    /// Makes `files()` throw (the no-metadata / query-failure case; nil
    /// clears the switch).
    func setFilesError(_ error: Error?) {
        lock.lock(); storedFilesError = error; lock.unlock()
    }

    /// How many times `files()` was called — the Properties model's
    /// per-pass plumbing proof.
    var filesCallCount: Int {
        lock.lock(); defer { lock.unlock() }
        return storedFilesCallCount
    }

    /// The piece status `pieceStatus()` returns (default: the empty, inert
    /// stub value).
    func setPieceStatus(_ status: TorrentPieceStatus) {
        lock.lock(); storedPieceStatus = status; lock.unlock()
    }

    /// Makes `pieceStatus()` throw (nil clears the switch).
    func setPieceStatusError(_ error: Error?) {
        lock.lock(); storedPieceStatusError = error; lock.unlock()
    }

    /// How many times `pieceStatus()` was called.
    var pieceStatusCallCount: Int {
        lock.lock(); defer { lock.unlock() }
        return storedPieceStatusCallCount
    }

    /// The per-piece availability counts `pieceAvailability()` returns
    /// (default: empty — the real engine's "not tracked" answer).
    func setPieceAvailability(_ availability: [Int]) {
        lock.lock(); storedAvailability = availability; lock.unlock()
    }

    /// Makes `pieceAvailability()` throw (nil clears the switch).
    func setPieceAvailabilityError(_ error: Error?) {
        lock.lock(); storedAvailabilityError = error; lock.unlock()
    }

    /// How many times `pieceAvailability()` was called.
    var pieceAvailabilityCallCount: Int {
        lock.lock(); defer { lock.unlock() }
        return storedAvailabilityCallCount
    }

    // The lock sections below live in SYNCHRONOUS helpers (the record()
    // idiom this file already uses): NSLock's lock/unlock are annotated
    // unavailable-from-async in current SDKs, and the file's pre-existing
    // async methods (status(), saveResumeData(), the protocol members)
    // carry that warning — the new methods deliberately do NOT add to it.

    /// Synchronous snapshot seam for files(): counts the call and copies
    /// out the value + error switch under the lock.
    private func takeFilesSnapshot() -> (files: [TorrentFile], error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        storedFilesCallCount += 1
        return (storedFiles, storedFilesError)
    }

    /// Synchronous snapshot seam for pieceStatus() (same shape as above).
    private func takePieceStatusSnapshot() -> (status: TorrentPieceStatus, error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        storedPieceStatusCallCount += 1
        return (storedPieceStatus, storedPieceStatusError)
    }

    /// Synchronous snapshot seam for pieceAvailability() (same shape).
    private func takeAvailabilitySnapshot() -> (availability: [Int], error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        storedAvailabilityCallCount += 1
        return (storedAvailability, storedAvailabilityError)
    }

    func files() async throws -> [TorrentFile] {
        let snapshot = takeFilesSnapshot()
        if let error = snapshot.error { throw error }
        return snapshot.files
    }

    func pieceStatus() async throws -> TorrentPieceStatus {
        let snapshot = takePieceStatusSnapshot()
        if let error = snapshot.error { throw error }
        return snapshot.status
    }

    func pieceAvailability() async throws -> [Int] {
        let snapshot = takeAvailabilitySnapshot()
        if let error = snapshot.error { throw error }
        return snapshot.availability
    }

    func filePriorities() async throws -> [FilePriority] { [] }
    func setFileSelection(indices: [Int], enabled: Bool) async throws {}
    func peers() async throws -> [TorrentPeer] { [] }
    func trackers() async throws -> [TorrentTracker] { [] }
    func setDownloadLimit(bytesPerSecond: Int?) async throws {}
    func setUploadLimit(bytesPerSecond: Int?) async throws {}
    func downloadLimit() async throws -> Int? { nil }
    func uploadLimit() async throws -> Int? { nil }
    func moveQueuePosition(_ direction: QueueDirection) async throws {}
    func setQueuePosition(_ position: Int) async throws {}
}

// MARK: - FakeEngine

/// A `TorrentEngine` double: an in-memory session of `FakeTorrent`s,
/// injectable add/remove errors, recorded add/remove traffic, and recorded
/// start/stop counts (improvement 1: AppSessionHolderTests proves the
/// composition-root bootstrap runs the session start AT MOST ONCE). The
/// global-limit/persistence surface is inert (the view model and executor
/// never touch it). The 2026-12-26 selftest trim added two more recorded
/// surfaces: the last `start(settings:)` value (the composition root's
/// settings-flow proof) and the registered event handler with a
/// `deliverEvent(_:)` control (the view model's event wake-up proof).
final class FakeEngine: TorrentEngine, @unchecked Sendable {

    let engineInfo = EngineInfo(engineID: "fake-engine", versionString: "0.0.0")
    let capabilities = EngineCapabilities([])

    private let lock = NSLock()
    private var storedTorrents: [TorrentID: FakeTorrent] = [:]
    private var storedAddError: Error?
    private var storedRemoveError: Error?
    private var addCounter = 0
    private var storedAddedData: [Data] = []
    private var storedAddedLinks: [String] = []
    private var storedAddedSavePaths: [URL] = []
    // Quit/restart persistence recording: the add OPTIONS' paused flag and
    // resume blob, in add order — restoreLibrary's contract is that the
    // persisted record's state and the engine's auto-persisted blob reach
    // the add options.
    private var storedAddedPaused: [Bool] = []
    private var storedAddedResumeData: [Data?] = []
    /// When true, adds that CARRY resume data fail (the restore-side
    /// fallback test: a stale/corrupt blob must not cost the torrent —
    /// restoreLibrary retries once without it). Adds without a blob
    /// succeed, so the fallback is observable.
    private var storedFailAddsCarryingResumeData = false
    private var storedRemovals: [(TorrentID, Bool)] = []
    private var storedStartCount = 0
    private var storedStopCount = 0
    // The quit-path session-state save (AppSessionHolder.persistForTermination).
    private var storedSaveSessionStateCount = 0
    // The settings the session was last started with (2026-12-26 selftest
    // trim): AppEnvironmentTests proves the composition root's
    // settings-construction path flows the injected directories into
    // start(settings:) — the recorded value is the proof.
    private var storedLastStartSettings: SessionSettings?
    // The registered event handler (2026-12-26 selftest trim): the view
    // model's event wake-up test delivers a synthesized event through the
    // handler attach() registered — the real libtorrent alert loop's side
    // stays in the `alerts` selftest scenario.
    private var storedEventHandler: EngineEventHandler?

    // MARK: Lifecycle recording (improvement 1)

    /// How many times `start(settings:)` was called — the composition-root
    /// idempotency proof (bootstrap at most once process-wide).
    var startCount: Int {
        lock.lock(); defer { lock.unlock() }
        return storedStartCount
    }

    /// How many times `stop()` was called.
    var stopCount: Int {
        lock.lock(); defer { lock.unlock() }
        return storedStopCount
    }

    // MARK: Test control surface

    func setAddError(_ error: Error?) {
        lock.lock(); storedAddError = error; lock.unlock()
    }

    func setRemoveError(_ error: Error?) {
        lock.lock(); storedRemoveError = error; lock.unlock()
    }

    /// The torrent the session knows under `id` (for status control), or nil.
    func fakeTorrent(_ id: TorrentID) -> FakeTorrent? {
        lock.lock(); defer { lock.unlock() }
        return storedTorrents[id]
    }

    /// Removes a torrent from the session map WITHOUT going through
    /// `removeTorrent` — simulates the torrent vanishing from under the view
    /// model (the remove-vs-refresh race's session side).
    func forget(_ id: TorrentID) {
        lock.lock(); storedTorrents[id] = nil; lock.unlock()
    }

    /// The `Data` payloads the session received via `addTorrent`, in order.
    var addedData: [Data] {
        lock.lock(); defer { lock.unlock() }
        return storedAddedData
    }

    /// The magnet links the session received via `addMagnet`, in order.
    var addedLinks: [String] {
        lock.lock(); defer { lock.unlock() }
        return storedAddedLinks
    }

    /// The `options.savePath` values the session received via
    /// `addTorrent`/`addMagnet`, in order — piece 5b's proof that the
    /// save-path provider / explicit-override plumbing reaches the engine
    /// (F8's one-recorded-field extension; the double still implements the
    /// frozen protocol as-is, it never extends it).
    var addedSavePaths: [URL] {
        lock.lock(); defer { lock.unlock() }
        return storedAddedSavePaths
    }

    /// The (id, deleteFiles) pairs the session received via `removeTorrent`,
    /// in order — proves the flag the executor/view model passes through.
    var removals: [(TorrentID, Bool)] {
        lock.lock(); defer { lock.unlock() }
        return storedRemovals
    }

    /// The `options.paused` values the session received via
    /// `addTorrent`/`addMagnet`, in order (quit/restart persistence).
    var addedPaused: [Bool] {
        lock.lock(); defer { lock.unlock() }
        return storedAddedPaused
    }

    /// The `options.resumeData` values the session received via
    /// `addTorrent`/`addMagnet`, in order (nil = no blob passed).
    var addedResumeData: [Data?] {
        lock.lock(); defer { lock.unlock() }
        return storedAddedResumeData
    }

    /// How many times `saveSessionState()` was called — the quit-path
    /// session-state save (AppSessionHolder.persistForTermination).
    var saveSessionStateCount: Int {
        lock.lock(); defer { lock.unlock() }
        return storedSaveSessionStateCount
    }

    /// The settings the most recent `start(settings:)` received (nil if the
    /// session was never started) — the composition-root settings-flow proof
    /// (AppEnvironmentTests; 2026-12-26 selftest trim).
    var lastStartSettings: SessionSettings? {
        lock.lock(); defer { lock.unlock() }
        return storedLastStartSettings
    }

    /// Delivers a synthesized engine event through the handler most recently
    /// registered via `setEventHandler(_:)` — ON THE MAIN ACTOR, matching the
    /// protocol's threading contract ("the handler is invoked on the main
    /// actor"). The test-side stand-in for the real alert loop's delivery;
    /// no handler registered is a no-op (the view model's wake-up test fails
    /// if `attach()` never registered one — the absence is the failure).
    @MainActor
    func deliverEvent(_ event: EngineEvent) {
        lock.lock()
        let handler = storedEventHandler
        lock.unlock()
        handler?(event)
    }

    /// Makes adds that CARRY resume data fail (the restore-fallback test
    /// control; see the stored field's doc).
    func setFailAddsCarryingResumeData(_ fail: Bool) {
        lock.lock(); storedFailAddsCarryingResumeData = fail; lock.unlock()
    }

    // MARK: TorrentEngine protocol

    func start(settings: SessionSettings) async throws {
        lock.lock()
        storedStartCount += 1
        storedLastStartSettings = settings
        lock.unlock()
    }
    func stop() async {
        lock.lock(); storedStopCount += 1; lock.unlock()
    }
    func setEventHandler(_ handler: EngineEventHandler?) async {
        lock.lock(); storedEventHandler = handler; lock.unlock()
    }

    func addTorrent(data: Data, options: TorrentAddOptions) async throws -> TorrentID {
        lock.lock()
        if let error = storedAddError { lock.unlock(); throw error }
        if storedFailAddsCarryingResumeData && options.resumeData != nil {
            // The ATTEMPT is recorded before the throw — the restore-
            // fallback test asserts on the attempt sequence (blob-carrying
            // attempt first, blob-less retry second), including the failed
            // one. No torrent is created for a failed add.
            storedAddedData.append(data)
            storedAddedSavePaths.append(options.savePath)
            storedAddedPaused.append(options.paused)
            storedAddedResumeData.append(options.resumeData)
            lock.unlock()
            throw FakeEngineError.addRejected
        }
        addCounter += 1
        let id = "fake-\(addCounter)"
        storedAddedData.append(data)
        storedAddedSavePaths.append(options.savePath)
        storedAddedPaused.append(options.paused)
        storedAddedResumeData.append(options.resumeData)
        storedTorrents[id] = FakeTorrent(
            id: id, status: makeFakeStatus(name: "", progress: 0.0, state: .queued))
        lock.unlock()
        return id
    }

    func addMagnet(link: String, options: TorrentAddOptions) async throws -> TorrentID {
        lock.lock()
        if let error = storedAddError { lock.unlock(); throw error }
        if storedFailAddsCarryingResumeData && options.resumeData != nil {
            // Same attempt-recording rule as addTorrent above.
            storedAddedLinks.append(link)
            storedAddedSavePaths.append(options.savePath)
            storedAddedPaused.append(options.paused)
            storedAddedResumeData.append(options.resumeData)
            lock.unlock()
            throw FakeEngineError.addRejected
        }
        addCounter += 1
        let id = "fake-\(addCounter)"
        storedAddedLinks.append(link)
        storedAddedSavePaths.append(options.savePath)
        storedAddedPaused.append(options.paused)
        storedAddedResumeData.append(options.resumeData)
        storedTorrents[id] = FakeTorrent(
            id: id, status: makeFakeStatus(name: "", progress: 0.0, state: .queued))
        lock.unlock()
        return id
    }

    func removeTorrent(id: TorrentID, deleteFiles: Bool) async throws {
        lock.lock()
        if let error = storedRemoveError { lock.unlock(); throw error }
        storedRemovals.append((id, deleteFiles))
        storedTorrents[id] = nil
        lock.unlock()
    }

    // The refresh-race repro seam (2026-12-27 vanished-magnet bug), other
    // half: an optional gate awaited by the NEXT torrents() call AFTER its
    // snapshot is taken — the resumed call returns a snapshot that PREDATES
    // whatever the test adds while the pass is suspended (the stale-snapshot
    // interleaving). One-shot; nil (default) = pre-seam behavior.
    private var storedSnapshotGate: SuspensionGate?

    /// Arms (or disarms, nil) the next-call torrents() suspension gate.
    func setSnapshotGate(_ gate: SuspensionGate?) {
        lock.lock(); storedSnapshotGate = gate; lock.unlock()
    }

    func torrents() async -> [TorrentID: any Torrent] {
        lock.lock()
        var snapshot: [TorrentID: any Torrent] = [:]
        for (id, torrent) in storedTorrents { snapshot[id] = torrent }
        let gate = storedSnapshotGate
        storedSnapshotGate = nil // one-shot
        lock.unlock()
        // Suspended AFTER the snapshot: the test adds a torrent while the
        // pass is in flight, then releases — the pass resumes holding a
        // snapshot that predates the add.
        if let gate { await gate.wait() }
        return snapshot
    }

    func torrent(id: TorrentID) async -> (any Torrent)? {
        lock.lock(); defer { lock.unlock() }
        return storedTorrents[id]
    }

    func setGlobalDownloadLimit(bytesPerSecond: Int?) async {}
    func setGlobalUploadLimit(bytesPerSecond: Int?) async {}
    func globalDownloadLimit() async -> Int? { nil }
    func globalUploadLimit() async -> Int? { nil }
    func saveSessionState() async throws {
        lock.lock(); storedSaveSessionStateCount += 1; lock.unlock()
    }

    // MARK: Queue management (2026-12-27 queue-management enhancement)

    // 🔴 Recorded via a small synchronous box, NOT the engine's own `lock`
    // directly: NSLock calls inside `async` functions are the test target's
    // PRE-EXISTING warning class (FakeEngine NSLock Swift-6 "unavailable
    // from asynchronous contexts" ×10) and the gate admits ZERO new
    // warnings from changed files — the box's lock calls live in a SYNC
    // method, so the async protocol members add none.
    private let queueLimitsRecorder = QueueLimitsRecorder()

    /// The limits most recently applied via `setQueueLimits(_:)` (nil if
    /// never applied) — the live-apply proof surface for tests. The
    /// CONSTRUCTION-side limits are `lastStartSettings` (SessionSettings
    /// carries them); this records the running-session changes only.
    var lastQueueLimits: QueueLimits? {
        queueLimitsRecorder.snapshot()
    }

    func setQueueLimits(_ limits: QueueLimits) async {
        queueLimitsRecorder.record(limits)
    }

    func queueLimits() async -> QueueLimits {
        queueLimitsRecorder.snapshot()
            ?? QueueLimits(maxActiveDownloads: nil, maxActiveSeeds: nil)
    }
}

/// Lock-guarded queue-limits recorder (see FakeEngine's use site for why
/// the box exists — zero new NSLock-in-async warnings). `@unchecked
/// Sendable` over an NSLock-guarded field, the house double's pattern.
private final class QueueLimitsRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: QueueLimits?

    func record(_ limits: QueueLimits) {
        lock.lock(); stored = limits; lock.unlock()
    }

    func snapshot() -> QueueLimits? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
}
