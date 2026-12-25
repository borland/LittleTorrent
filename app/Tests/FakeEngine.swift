import Foundation
@testable import LittleTorrent

// In-memory test doubles for the FROZEN TorrentEngine / Torrent protocols
// (Engine/ is frozen at c66f74f — these doubles implement the protocol as-is;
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
}

// MARK: - Status factory

/// A `TorrentStatus` with inert defaults for the fields the app layer does
/// not read; `name`/`progress`/`state` are the three the view model maps
/// onto rows.
func makeFakeStatus(
    name: String = "",
    progress: Double = 0.0,
    state: TorrentState = .queued
) -> TorrentStatus {
    TorrentStatus(
        name: name,
        progress: progress,
        downloadRate: 0,
        uploadRate: 0,
        state: state,
        totalSize: 0,
        wantedSize: 0,
        savePath: URL(fileURLWithPath: "/tmp"),
        peerCount: 0,
        seedCount: 0,
        etaSeconds: nil,
        availability: 0.0,
        queuePosition: 0,
        autoManaged: true,
        hasMetadata: !name.isEmpty
    )
}

// MARK: - FakeTorrent

/// A `Torrent` double: a configurable status snapshot, a status-throw
/// switch, and a recorded call log (the ORDER of pause/setAutoManage calls
/// is what `testStopOrdersSetAutoManageBeforePause` proves — the D1
/// ordering, 2i/3c). Everything the app layer never calls is an inert stub.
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

    // The rest of the frozen protocol: the app layer never calls these —
    // inert stubs, deliberately NOT recorded (a call here would be a view
    // model reaching beyond its contract).

    func files() async throws -> [TorrentFile] { [] }
    func filePriorities() async throws -> [FilePriority] { [] }
    func setFileSelection(indices: [Int], enabled: Bool) async throws {}
    func pieceStatus() async throws -> TorrentPieceStatus {
        TorrentPieceStatus(pieceCount: 0, pieceLength: 0, havePieces: [])
    }
    func peers() async throws -> [TorrentPeer] { [] }
    func trackers() async throws -> [TorrentTracker] { [] }
    func setDownloadLimit(bytesPerSecond: Int?) async throws {}
    func setUploadLimit(bytesPerSecond: Int?) async throws {}
    func downloadLimit() async throws -> Int? { nil }
    func uploadLimit() async throws -> Int? { nil }
    func moveQueuePosition(_ direction: QueueDirection) async throws {}
    func setQueuePosition(_ position: Int) async throws {}
    func saveResumeData() async throws -> Data { Data() }
}

// MARK: - FakeEngine

/// A `TorrentEngine` double: an in-memory session of `FakeTorrent`s,
/// injectable add/remove errors, recorded add/remove traffic, and recorded
/// start/stop counts (improvement 1: AppSessionHolderTests proves the
/// composition-root bootstrap runs the session start AT MOST ONCE). The
/// global-limit/persistence surface is inert (the view model and executor
/// never touch it).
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
    private var storedRemovals: [(TorrentID, Bool)] = []
    private var storedStartCount = 0
    private var storedStopCount = 0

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

    // MARK: TorrentEngine protocol

    func start(settings: SessionSettings) async throws {
        lock.lock(); storedStartCount += 1; lock.unlock()
    }
    func stop() async {
        lock.lock(); storedStopCount += 1; lock.unlock()
    }
    func setEventHandler(_ handler: EngineEventHandler?) async {}

    func addTorrent(data: Data, options: TorrentAddOptions) async throws -> TorrentID {
        lock.lock()
        if let error = storedAddError { lock.unlock(); throw error }
        addCounter += 1
        let id = "fake-\(addCounter)"
        storedAddedData.append(data)
        storedAddedSavePaths.append(options.savePath)
        storedTorrents[id] = FakeTorrent(
            id: id, status: makeFakeStatus(name: "", progress: 0.0, state: .queued))
        lock.unlock()
        return id
    }

    func addMagnet(link: String, options: TorrentAddOptions) async throws -> TorrentID {
        lock.lock()
        if let error = storedAddError { lock.unlock(); throw error }
        addCounter += 1
        let id = "fake-\(addCounter)"
        storedAddedLinks.append(link)
        storedAddedSavePaths.append(options.savePath)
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

    func torrents() async -> [TorrentID: any Torrent] {
        lock.lock(); defer { lock.unlock() }
        var snapshot: [TorrentID: any Torrent] = [:]
        for (id, torrent) in storedTorrents { snapshot[id] = torrent }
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
    func saveSessionState() async throws {}
}