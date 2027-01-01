import Foundation
@testable import LittleTorrent

// In-memory test doubles for the TorrentEngine / Torrent protocols,
// implementing them as they stand. Unit tests drive the pure app-layer
// logic against these doubles; integration against the REAL
// LibTorrentEngine stays in the LT_SELFTEST harness.

// MARK: - Error the doubles throw on command

/// Distinct error values so a test can assert the error surfaced
/// untouched (the app layer never wraps engine errors).
enum FakeEngineError: Error {
    case addRejected
    case removeRejected
    case statusThrew
    /// saveResumeData()' throw switch — a failed blob save must remove
    /// NOTHING.
    case resumeSaveFailed
    /// files()' throw switch — the no-metadata / query-failure case (the
    /// real bridge returns nil and the engine throws).
    case filesThrew
    /// pieceStatus()' throw switch — same shape as filesThrew.
    case pieceStatusThrew
    /// pieceAvailability()' throw switch — same shape as filesThrew.
    case pieceAvailabilityThrew
}

// MARK: - Suspension gate (refresh-race repro seam)

/// One-shot suspension seam for the refresh-race / in-flight-stop
/// reproduction tests:
/// `wait()` suspends until `release()`; calls after release return
/// immediately. `hasEntered` is the bounded-poll signal that the seam
/// was reached.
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

/// Defaults are inert for fields the app layer doesn't read; the mapped
/// fields (name/progress/state, rates, peers) are configurable, with
/// defaults staying 0 so existing call sites keep asserting zero states.
func makeFakeStatus(
    name: String = "",
    progress: Double = 0.0,
    state: TorrentState = .queued,
    downloadRate: Int = 0,
    uploadRate: Int = 0,
    peerCount: Int = 0,
    seedCount: Int = 0,
    // The refresh pass re-reads the row's save path from the status;
    // wiring tests need a value distinct from the default.
    savePath: URL = URL(fileURLWithPath: "/tmp"),
    // libtorrent's paused shape is paused && NOT auto-managed (a paused
    // auto-managed torrent reads .queued), so held-row tests need the
    // honest shape.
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

/// A `Torrent` double: a configurable status snapshot, throw switches,
/// and a recorded call log — the recorded call ORDER is what the
/// ordering tests assert. Everything the app layer never calls is an
/// inert stub.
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

    /// Makes `status()` throw.
    func setStatusError(_ error: Error?) {
        lock.lock(); storedStatusError = error; lock.unlock()
    }

    // Refresh-race repro seam: armed, the first status() call suspends
    // until the gate is released, so a test can interleave an add or a
    // remove in that window. nil (default) = no seam.
    private var storedStatusGate: SuspensionGate?

    /// Arms (or disarms, nil) the status() suspension gate.
    func setStatusGate(_ gate: SuspensionGate?) {
        lock.lock(); storedStatusGate = gate; lock.unlock()
    }

    /// Synchronous snapshot seam — NSLock calls stay in sync helpers
    /// (see the lock note further down).
    private func takeStatusGate() -> SuspensionGate? {
        lock.lock(); defer { lock.unlock() }
        return storedStatusGate
    }

    var recordedCalls: [String] {
        lock.lock(); defer { lock.unlock() }
        return storedCalls
    }

    private func record(_ call: String) {
        lock.lock(); storedCalls.append(call); lock.unlock()
    }

    // MARK: Torrent protocol

    func status() async throws -> TorrentStatus {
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

    // saveResumeData is recorded: the quit path must request it for every
    // torrent. The returned blob is configurable (default empty) so
    // restore-side tests can seed one.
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

    // In-flight-stop repro seam: armed, saveResumeData() suspends until
    // the gate is released, so a test can interleave a SECOND stop while
    // the first is still inside its save. nil (default) = no seam.
    private var storedResumeSaveGate: SuspensionGate?

    /// Arms (or disarms, nil) the saveResumeData() suspension gate.
    func setResumeSaveGate(_ gate: SuspensionGate?) {
        lock.lock(); storedResumeSaveGate = gate; lock.unlock()
    }

    private func takeResumeSaveGate() -> SuspensionGate? {
        lock.lock(); defer { lock.unlock() }
        return storedResumeSaveGate
    }

    func saveResumeData() async throws -> Data {
        record("saveResumeData")
        if let gate = takeResumeSaveGate() { await gate.wait() }
        lock.lock()
        let error = storedResumeBlobError
        let blob = storedResumeBlob
        lock.unlock()
        if let error { throw error }
        return blob
    }

    // files()/pieceStatus()/pieceAvailability(): TorrentPropertiesModel
    // calls all three on every refresh pass — configurable values + throw
    // switches + call counts. The rest of the protocol is inert stubs,
    // deliberately NOT recorded (a call there would be the view model
    // reaching beyond its contract).

    private var storedFiles: [TorrentFile] = []
    private var storedFilesError: Error?
    private var storedFilesCallCount = 0
    private var storedPieceStatus = TorrentPieceStatus(
        pieceCount: 0, pieceLength: 0, havePieces: [])
    private var storedPieceStatusError: Error?
    private var storedPieceStatusCallCount = 0
    private var storedAvailability: [Int] = []
    private var storedAvailabilityError: Error?
    private var storedAvailabilityCallCount = 0

    /// The file list `files()` returns (default: empty).
    func setFiles(_ files: [TorrentFile]) {
        lock.lock(); storedFiles = files; lock.unlock()
    }

    /// Makes `files()` throw (nil clears the switch).
    func setFilesError(_ error: Error?) {
        lock.lock(); storedFilesError = error; lock.unlock()
    }

    /// How many times `files()` was called.
    var filesCallCount: Int {
        lock.lock(); defer { lock.unlock() }
        return storedFilesCallCount
    }

    /// The piece status `pieceStatus()` returns.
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
    /// (default: empty).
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

    // Lock sections live in synchronous helpers: NSLock's lock/unlock are
    // marked unavailable-from-async in current SDKs, and these methods
    // deliberately add no such warnings.

    private func takeFilesSnapshot() -> (files: [TorrentFile], error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        storedFilesCallCount += 1
        return (storedFiles, storedFilesError)
    }

    private func takePieceStatusSnapshot() -> (status: TorrentPieceStatus, error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        storedPieceStatusCallCount += 1
        return (storedPieceStatus, storedPieceStatusError)
    }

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
    // moveQueuePosition is recorded so the moveToTop tests assert the
    // exact direction that reached the engine; setQueuePosition stays an
    // inert stub — the app layer never calls it.
    func moveQueuePosition(_ direction: QueueDirection) async throws {
        record("moveQueuePosition(\(direction))")
    }
    func setQueuePosition(_ position: Int) async throws {}
}

// MARK: - FakeEngine

/// A `TorrentEngine` double: an in-memory session of `FakeTorrent`s,
/// injectable add/remove errors, recorded add/remove traffic and
/// start/stop counts, the last `start(settings:)` value, and a
/// registered event handler with a `deliverEvent(_:)` control. The
/// global-limit surface is inert.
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
    // The add options' paused flag and resume blob, in add order.
    private var storedAddedPaused: [Bool] = []
    private var storedAddedResumeData: [Data?] = []
    /// When true, adds that CARRY resume data fail — a stale/corrupt blob
    /// must not cost the torrent (restoreLibrary retries once without it).
    /// Adds without a blob succeed, so the fallback is observable.
    private var storedFailAddsCarryingResumeData = false
    private var storedRemovals: [(TorrentID, Bool)] = []
    private var storedStartCount = 0
    private var storedStopCount = 0
    private var storedSaveSessionStateCount = 0
    private var storedLastStartSettings: SessionSettings?
    // The handler setEventHandler registered.
    private var storedEventHandler: EngineEventHandler?

    // MARK: Lifecycle recording

    /// How many times `start(settings:)` was called.
    var startCount: Int {
        lock.lock(); defer { lock.unlock() }
        return storedStartCount
    }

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
    /// `removeTorrent` — simulates the torrent vanishing from under the
    /// view model.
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
    /// `addTorrent`/`addMagnet`, in order.
    var addedSavePaths: [URL] {
        lock.lock(); defer { lock.unlock() }
        return storedAddedSavePaths
    }

    /// The (id, deleteFiles) pairs the session received via `removeTorrent`,
    /// in order.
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

    /// How many times `saveSessionState()` was called.
    var saveSessionStateCount: Int {
        lock.lock(); defer { lock.unlock() }
        return storedSaveSessionStateCount
    }

    /// The settings the most recent `start(settings:)` received (nil if the
    /// session was never started).
    var lastStartSettings: SessionSettings? {
        lock.lock(); defer { lock.unlock() }
        return storedLastStartSettings
    }

    /// Delivers a synthesized event through the registered handler, on the
    /// main actor per the protocol's threading contract. No handler
    /// registered is a no-op.
    @MainActor
    func deliverEvent(_ event: EngineEvent) {
        lock.lock()
        let handler = storedEventHandler
        lock.unlock()
        handler?(event)
    }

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
            // The attempt is recorded before the throw — the
            // restore-fallback test asserts the attempt sequence (blob-
            // carrying attempt first, blob-less retry second). No torrent
            // is created for a failed add.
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

    // The refresh-race seam, other half: the gate is awaited by the next
    // torrents() call AFTER its snapshot is taken, so the resumed call
    // returns a snapshot that predates whatever the test adds while the
    // pass is suspended. One-shot; nil (default) = no seam.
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
        // Suspended AFTER the snapshot — that's the whole point.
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

    // MARK: Queue management

    // Recorded via a small synchronous box, not this engine's `lock`:
    // NSLock calls inside async functions are the warning class the test
    // target avoids, so the box's lock calls live in a sync method.
    private let queueLimitsRecorder = QueueLimitsRecorder()

    /// The limits most recently applied via `setQueueLimits(_:)` —
    /// running-session changes only; construction-side limits ride
    /// `lastStartSettings`.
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

/// See FakeEngine's use site for why the box exists. `@unchecked
/// Sendable` over an NSLock-guarded field.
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
