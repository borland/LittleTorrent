import Combine
import XCTest
@testable import LittleTorrent

// The view model's pure logic — guards, mutation orderings, row
// bookkeeping, refresh behavior — against the in-memory FakeEngine.

final class TorrentListViewModelTests: XCTestCase {

    private let savePath = URL(fileURLWithPath: "/tmp/lt-xctest-viewmodel")

    private func makeViewModel(engine: FakeEngine) async -> TorrentListViewModel {
        await TorrentListViewModel(engine: engine, savePath: savePath)
    }

    // MARK: Guards

    func testStartUnknownIDThrows() async {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let bogusID: TorrentID = "0123456789abcdef0123456789abcdef01234567"
        do {
            try await vm.start(id: bogusID)
            XCTFail("start(bogus) did not throw")
        } catch let error as TorrentListError {
            guard case .unknownTorrent(let threwID) = error else {
                XCTFail("wrong TorrentListError case: \(error)")
                return
            }
            XCTAssertEqual(threwID, bogusID)
        } catch {
            XCTFail("wrong error type: \(error)")
        }
    }

    func testStopUnknownIDThrows() async {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let bogusID: TorrentID = "0123456789abcdef0123456789abcdef01234567"
        do {
            try await vm.stop(id: bogusID)
            XCTFail("stop(bogus) did not throw")
        } catch let error as TorrentListError {
            guard case .unknownTorrent(let threwID) = error else {
                XCTFail("wrong TorrentListError case: \(error)")
                return
            }
            XCTAssertEqual(threwID, bogusID)
        } catch {
            XCTFail("wrong error type: \(error)")
        }
    }

    // MARK: App-level stop ordering / start resume

    func testStopSavesResumeDataThenRemovesFromEngine() async throws {
        // Order is load-bearing: save the blob first, remove second —
        // a remove-first mutation fails the failure-path tests below.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        // Observed first so the post-stop facts are a real transition.
        torrent.setStatus(makeFakeStatus(name: "test1", progress: 0.5,
                                         state: .downloading,
                                         downloadRate: 4096, uploadRate: 2048,
                                         peerCount: 3, seedCount: 1))
        await vm.refreshStatuses()

        try await vm.stop(id: id)

        XCTAssertEqual(torrent.recordedCalls, ["saveResumeData"],
                       "stop must save the resume blob (and nothing else "
                       + "on the torrent — no pause, no setAutoManage)")
        XCTAssertEqual(engine.removals.map { $0.0 }, [id],
                       "stop must remove from the engine")
        XCTAssertEqual(engine.removals.map { $0.1 }, [false],
                       "with deleteFiles: false")
        let gone = await engine.torrent(id: id)
        XCTAssertNil(gone, "the torrent must be gone from the engine's view")

        let rows = await vm.rows
        XCTAssertEqual(rows.count, 1, "the row SURVIVES the stop (app-level Stopped)")
        XCTAssertEqual(rows.first?.state, .stopped)
        XCTAssertEqual(rows.first?.name, "test1",
                       "the last-observed name remains true of the data on disk")
        XCTAssertEqual(rows.first?.progress, 0.5,
                       "the last-observed progress remains true of the data on disk")
        XCTAssertEqual(rows.first?.downloadRate, 0, "honest-zero rates (no engine presence)")
        XCTAssertEqual(rows.first?.uploadRate, 0)
        XCTAssertEqual(rows.first?.peerCount, 0)
        XCTAssertEqual(rows.first?.seedCount, 0)
    }

    func testStopRefusesWhenBlobSaveFails() async throws {
        // A failed blob save must remove nothing — removing without the
        // save would silently lose everything downloaded since the blob.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        torrent.setStatus(makeFakeStatus(name: "test1", state: .downloading))
        await vm.refreshStatuses()
        torrent.setResumeBlobError(FakeEngineError.resumeSaveFailed)

        do {
            try await vm.stop(id: id)
            XCTFail("stop with a failed blob save did not throw")
        } catch let error as FakeEngineError {
            guard case .resumeSaveFailed = error else {
                XCTFail("wrong engine error surfaced: \(error)")
                return
            }
        } catch {
            XCTFail("wrong error type: \(error)")
        }

        XCTAssertTrue(engine.removals.isEmpty,
                      "a failed save must remove NOTHING (the refuse rule)")
        XCTAssertEqual(torrent.recordedCalls, ["saveResumeData"],
                       "the save was attempted (and failed)")
        let rows = await vm.rows
        XCTAssertEqual(rows.first?.state, .downloading,
                       "the row is UNCHANGED by a refused stop — not .stopped")
    }

    func testStopKeepsBlobWhenRemovalFails() async throws {
        // A removal failing after a successful save also throws — blob
        // saved, torrent still in the engine, so a retry is safe.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        torrent.setStatus(makeFakeStatus(name: "test1", state: .downloading))
        await vm.refreshStatuses()
        torrent.setResumeBlob(Data("resume-blob".utf8)) // the save succeeds
        engine.setRemoveError(FakeEngineError.removeRejected)

        do {
            try await vm.stop(id: id)
            XCTFail("stop with a failed removal did not throw")
        } catch let error as FakeEngineError {
            guard case .removeRejected = error else {
                XCTFail("wrong engine error surfaced: \(error)")
                return
            }
        } catch {
            XCTFail("wrong error type: \(error)")
        }

        XCTAssertEqual(torrent.recordedCalls, ["saveResumeData"],
                       "the blob save landed BEFORE the failed removal")
        let stillThere = await engine.torrent(id: id)
        XCTAssertNotNil(stillThere,
                        "the torrent is still in the engine (retry-safe)")
        let rows = await vm.rows
        XCTAssertNotEqual(rows.first?.state, .stopped,
                          "a failed stop leaves the row out of the stopped state")
    }

    func testStopOnStoppedRowIsIdempotentNoOp() async throws {
        // Stopping an already-stopped row is a successful no-op.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        try await vm.stop(id: id)
        XCTAssertEqual(engine.removals.count, 1)
        XCTAssertEqual(torrent.recordedCalls, ["saveResumeData"])

        try await vm.stop(id: id)
        XCTAssertEqual(engine.removals.count, 1,
                       "the second stop must record NO new removal")
        let rows = await vm.rows
        XCTAssertEqual(rows.first?.state, .stopped)
    }

    func testConcurrentStopIsAnIdempotentNoOp() async throws {
        // A second Stop fired while the first is still suspended inside
        // its blob save (double-click, toggle + menu) must no-op: the
        // real engine's resume-request registry REFUSES a duplicate
        // in-flight save (resumeDataAlreadyPending — user-visible error
        // dialog, stop unapplied), so the view model must never issue
        // one. Pre-dedup this test sees two saveResumeData calls and two
        // removals.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        torrent.setStatus(makeFakeStatus(name: "test1", state: .downloading))
        await vm.refreshStatuses()
        let gate = SuspensionGate()
        torrent.setResumeSaveGate(gate)

        // The in-flight stop suspends inside saveResumeData.
        let inFlight = Task { try await vm.stop(id: id) }
        // Bounded poll until the first stop has entered the save.
        var waited = 0
        while !gate.hasEntered && waited < 100 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        guard gate.hasEntered else {
            XCTFail("the in-flight stop never reached saveResumeData"); return
        }

        // The duplicate must return WITHOUT touching the engine — bounded:
        // pre-dedup it hangs inside the same save gate instead of
        // returning, which is the failure this test must REPORT, not
        // reproduce as a hang.
        let duplicateDone = CompletionFlag()
        let duplicate = Task {
            try? await vm.stop(id: id)
            duplicateDone.value = true
        }
        var duplicateWaited = 0
        while !duplicateDone.value && duplicateWaited < 100 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            duplicateWaited += 1
        }
        gate.release()
        try await inFlight.value
        guard duplicateDone.value else {
            duplicate.cancel()
            XCTFail("the duplicate stop never returned — it reached the "
                    + "engine's save instead of no-opping")
            return
        }

        XCTAssertEqual(torrent.recordedCalls, ["saveResumeData"],
                       "the duplicate stop must not issue a second save")
        XCTAssertEqual(engine.removals.count, 1,
                       "exactly one removal — the in-flight stop's own")
        let rows = await vm.rows
        XCTAssertEqual(rows.first?.state, .stopped)
    }

    func testStartCallsResume() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        try await vm.start(id: id)
        XCTAssertEqual(torrent.recordedCalls, ["resume"])
    }

    // MARK: Row bookkeeping

    func testAddAppendsRowWithReturnedIDAndPassesDataThrough() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let bytes = Data("torrent-bytes".utf8)
        let id = try await vm.add(torrentData: bytes)
        let rows = await vm.rows
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.id, id)
        XCTAssertEqual(rows.first?.name, "")
        XCTAssertNil(rows.first?.state)
        XCTAssertEqual(rows.first?.progress, 0.0)
        XCTAssertEqual(engine.addedData, [bytes])
    }

    func testAddFailureCreatesNoRow() async {
        let engine = FakeEngine()
        engine.setAddError(FakeEngineError.addRejected)
        let vm = await makeViewModel(engine: engine)
        do {
            _ = try await vm.add(torrentData: Data("garbage".utf8))
            XCTFail("add did not throw")
        } catch {
            let rows = await vm.rows
            XCTAssertTrue(rows.isEmpty, "a failed add must create NO row, got \(rows.count)")
        }
    }

    func testAddMagnetRowEmptyNameUntilStatusArrives() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(
            link: "magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84&dn=alpine.iso")
        let rowsAtAdd = await vm.rows
        XCTAssertEqual(rowsAtAdd.count, 1)
        XCTAssertEqual(rowsAtAdd.first?.id, id)
        XCTAssertEqual(rowsAtAdd.first?.name, "")
        XCTAssertNil(rowsAtAdd.first?.state)
        XCTAssertEqual(engine.addedLinks, [
            "magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84&dn=alpine.iso"
        ])

        engine.fakeTorrent(id)?.setStatus(
            makeFakeStatus(name: "alpine.iso", progress: 0.0, state: .queued))
        await vm.refreshStatuses()
        let rowsAfter = await vm.rows
        XCTAssertEqual(rowsAfter.first?.name, "alpine.iso")
        XCTAssertEqual(rowsAfter.first?.state, .queued)
    }

    func testRemoveDropsRowAndPassesFlag() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        // The row must exist before the remove, or "row gone" proves nothing.
        let rowsBefore = await vm.rows
        XCTAssertTrue(rowsBefore.contains { $0.id == id })

        try await vm.remove(id: id, deleteFiles: false)
        let rowsAfter = await vm.rows
        XCTAssertFalse(rowsAfter.contains { $0.id == id }, "the row must be gone after remove")
        XCTAssertEqual(engine.removals.map { $0.0 }, [id])
        XCTAssertEqual(engine.removals.map { $0.1 }, [false])
    }

    func testRemoveDeleteFilesPassesTrue() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        try await vm.remove(id: id, deleteFiles: true)
        XCTAssertEqual(engine.removals.map { $0.1 }, [true])
    }

    func testRemoveFailureKeepsRow() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        engine.setRemoveError(FakeEngineError.removeRejected)
        do {
            try await vm.remove(id: id, deleteFiles: false)
            XCTFail("remove did not throw")
        } catch {
            let rows = await vm.rows
            XCTAssertTrue(rows.contains { $0.id == id },
                          "a failed remove must KEEP the row")
        }
    }

    // MARK: Refresh pass

    func testRefreshUpdatesRowsFromStatus() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        engine.fakeTorrent(id)?.setStatus(
            makeFakeStatus(name: "test1", progress: 0.4242, state: .downloading))
        await vm.refreshStatuses()
        let rows = await vm.rows
        XCTAssertEqual(rows.first?.name, "test1")
        XCTAssertEqual(rows.first?.progress, 0.4242)
        XCTAssertEqual(rows.first?.state, .downloading)
    }

    func testRefreshMapsRatesAndPeerCountsToRow() async throws {
        // Distinct non-zero values per field so a swapped mapping fails
        // by value.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        let rowsAtAdd = await vm.rows
        XCTAssertEqual(rowsAtAdd.first?.downloadRate, 0)
        XCTAssertEqual(rowsAtAdd.first?.uploadRate, 0)
        XCTAssertEqual(rowsAtAdd.first?.peerCount, 0)
        XCTAssertEqual(rowsAtAdd.first?.seedCount, 0)

        engine.fakeTorrent(id)?.setStatus(makeFakeStatus(
            name: "test1", progress: 0.5, state: .downloading,
            downloadRate: 1536, uploadRate: 1_048_576,
            peerCount: 12, seedCount: 3))
        await vm.refreshStatuses()
        let rows = await vm.rows
        XCTAssertEqual(rows.first?.downloadRate, 1536)
        XCTAssertEqual(rows.first?.uploadRate, 1_048_576)
        XCTAssertEqual(rows.first?.peerCount, 12)
        XCTAssertEqual(rows.first?.seedCount, 3)

        engine.fakeTorrent(id)?.setStatus(makeFakeStatus(
            name: "test1", progress: 1.0, state: .seeding,
            downloadRate: 0, uploadRate: 2048,
            peerCount: 5, seedCount: 5))
        await vm.refreshStatuses()
        let rowsAfter = await vm.rows
        XCTAssertEqual(rowsAfter.first?.downloadRate, 0)
        XCTAssertEqual(rowsAfter.first?.uploadRate, 2048)
        XCTAssertEqual(rowsAfter.first?.peerCount, 5)
        XCTAssertEqual(rowsAfter.first?.seedCount, 5)
    }

    func testRefreshDropsRowsVanishedFromSession() async throws {
        // Membership is the remover: there is deliberately no
        // torrentRemoved event.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        engine.fakeTorrent(id)?.setStatus(makeFakeStatus(name: "test1"))
        await vm.refreshStatuses()
        let rowsAfterPopulate = await vm.rows
        XCTAssertEqual(rowsAfterPopulate.count, 1)

        engine.forget(id) // the torrent vanishes from the session
        await vm.refreshStatuses()
        let rows = await vm.rows
        XCTAssertFalse(rows.contains { $0.id == id },
                       "a vanished torrent must drop its row")
        XCTAssertTrue(rows.isEmpty)
    }

    func testRefreshKeepsRowWhenStatusThrows() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        engine.fakeTorrent(id)?.setStatus(
            makeFakeStatus(name: "test1", progress: 0.5, state: .downloading))
        await vm.refreshStatuses()
        let rowsBeforeThrow = await vm.rows
        XCTAssertEqual(rowsBeforeThrow.first?.name, "test1")

        engine.fakeTorrent(id)?.setStatusError(FakeEngineError.statusThrew)
        await vm.refreshStatuses()
        let rowsAfterThrow = await vm.rows
        XCTAssertEqual(rowsAfterThrow.count, 1, "the row must be KEPT on a status throw")
        XCTAssertEqual(rowsAfterThrow.first?.name, "test1",
                       "the row must be unchanged on a status throw")

        engine.forget(id) // ...and gone from the session -> dropped
        await vm.refreshStatuses()
        let rowsAfterForget = await vm.rows
        XCTAssertFalse(rowsAfterForget.contains { $0.id == id })
        XCTAssertTrue(rowsAfterForget.isEmpty)
    }

    // MARK: Pause

    func testPauseAppliesSetAutoManageFalseThenPause() async throws {
        // Clearing auto-manage first is load-bearing: a bare pause leaves
        // the torrent auto-managed, reading .queued, and the auto-manager
        // can un-pause it.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        try await vm.pause(id: id)
        XCTAssertEqual(torrent.recordedCalls, ["setAutoManage(false)", "pause"])
        XCTAssertTrue(engine.removals.isEmpty,
                      "pause keeps engine membership — no removal")
    }

    func testPauseUnknownIDThrows() async {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let bogusID: TorrentID = "0123456789abcdef0123456789abcdef01234567"
        do {
            try await vm.pause(id: bogusID)
            XCTFail("pause(bogus) did not throw")
        } catch let error as TorrentListError {
            guard case .unknownTorrent(let threwID) = error else {
                XCTFail("wrong TorrentListError case: \(error)")
                return
            }
            XCTAssertEqual(threwID, bogusID)
        } catch {
            XCTFail("wrong error type: \(error)")
        }
    }

    // MARK: Force start

    func testForceStartAppliesSetAutoManageFalseThenResume() async throws {
        // Stands in for libtorrent 2.x's removed force_start. Auto-manage
        // must be cleared first: resuming while still auto-managed lets the
        // queue manager re-pause the torrent, undoing the force.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        try await vm.forceStart(id: id)
        XCTAssertEqual(torrent.recordedCalls, ["setAutoManage(false)", "resume"])
        XCTAssertTrue(engine.removals.isEmpty,
                      "force start keeps engine membership — no removal")
    }

    func testForceStartUnknownIDThrows() async {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let bogusID: TorrentID = "0123456789abcdef0123456789abcdef01234567"
        do {
            try await vm.forceStart(id: bogusID)
            XCTFail("forceStart(bogus) did not throw")
        } catch let error as TorrentListError {
            guard case .unknownTorrent(let threwID) = error else {
                XCTFail("wrong TorrentListError case: \(error)")
                return
            }
            XCTAssertEqual(threwID, bogusID)
        } catch {
            XCTFail("wrong error type: \(error)")
        }
    }

    func testBulkForceStartAppliesSequenceToEveryID() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id1 = try await vm.addMagnet(link: "magnet:?xt=urn:btih:aaa")
        let id2 = try await vm.addMagnet(link: "magnet:?xt=urn:btih:bbb")
        guard let t1 = engine.fakeTorrent(id1),
              let t2 = engine.fakeTorrent(id2) else {
            XCTFail("the session is missing a torrent"); return
        }
        try await vm.forceStart(ids: [id1, id2])
        XCTAssertEqual(t1.recordedCalls, ["setAutoManage(false)", "resume"])
        XCTAssertEqual(t2.recordedCalls, ["setAutoManage(false)", "resume"])
    }

    // MARK: Move to top

    func testMoveToTopSendsTheTopDirection() async throws {
        // The engine maps this to libtorrent's queue_position_top(); the
        // move only reorders the wait queue, so membership is kept.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        try await vm.moveToTop(id: id)
        XCTAssertEqual(torrent.recordedCalls, ["moveQueuePosition(top)"])
        XCTAssertTrue(engine.removals.isEmpty,
                      "move to top keeps engine membership — no removal")
    }

    func testMoveToTopUnknownIDThrows() async {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let bogusID: TorrentID = "0123456789abcdef0123456789abcdef01234567"
        do {
            try await vm.moveToTop(id: bogusID)
            XCTFail("moveToTop(bogus) did not throw")
        } catch let error as TorrentListError {
            guard case .unknownTorrent(let threwID) = error else {
                XCTFail("wrong TorrentListError case: \(error)")
                return
            }
            XCTAssertEqual(threwID, bogusID)
        } catch {
            XCTFail("wrong error type: \(error)")
        }
    }

    func testBulkMoveToTopMovesEveryID() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id1 = try await vm.addMagnet(link: "magnet:?xt=urn:btih:aaa")
        let id2 = try await vm.addMagnet(link: "magnet:?xt=urn:btih:bbb")
        guard let t1 = engine.fakeTorrent(id1),
              let t2 = engine.fakeTorrent(id2) else {
            XCTFail("the session is missing a torrent"); return
        }
        try await vm.moveToTop(ids: [id1, id2])
        XCTAssertEqual(t1.recordedCalls, ["moveQueuePosition(top)"])
        XCTAssertEqual(t2.recordedCalls, ["moveQueuePosition(top)"])
    }

    // MARK: Held-row enablement + mutations

    func testQueuedRowIsPauseableAndPauseSequenceSticks() async throws {
        // Pause takes a queued torrent out of the queue manager's hands, so
        // the hold sticks. (The real libtorrent half is the `library`
        // scenario's pause-canary.)
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        await vm.refreshStatuses() // the fake's default status: .queued
        let rows = await vm.rows
        XCTAssertEqual(rows.first?.state, .queued,
                       "the freshly added torrent reads .queued")
        XCTAssertTrue(rows.first?.startEnabled == true)
        XCTAssertTrue(rows.first?.pauseEnabled == true,
                      "a queued torrent IS pauseable now — Pause removes "
                      + "it from the queue manager's hands (the old rule "
                      + "disabled Pause here)")
        XCTAssertTrue(rows.first?.stopEnabled == true)
        try await vm.pause(id: id)
        XCTAssertEqual(torrent.recordedCalls, ["setAutoManage(false)", "pause"])
        XCTAssertTrue(engine.removals.isEmpty, "pause keeps engine membership")
    }

    func testPausedRowIsStoppableAndStopMakesItStopped() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        // The shape libtorrent produces for a held torrent: paused && NOT
        // auto-managed (paused + autoManaged would read .queued).
        torrent.setStatus(makeFakeStatus(name: "test1", progress: 0.5,
                                         state: .paused, autoManaged: false))
        await vm.refreshStatuses()
        let rows = await vm.rows
        XCTAssertEqual(rows.first?.state, .paused)
        XCTAssertTrue(rows.first?.stopEnabled == true,
                      "a paused torrent IS stoppable now — Stop is the "
                      + "app-level removal, meaningful on anything the "
                      + "engine still holds")
        XCTAssertFalse(rows.first?.pauseEnabled == true,
                       "an already-paused torrent has nothing to pause")
        XCTAssertTrue(rows.first?.startEnabled == true)
        try await vm.stop(id: id)
        XCTAssertEqual(torrent.recordedCalls, ["saveResumeData"])
        XCTAssertEqual(engine.removals.map { $0.0 }, [id])
        XCTAssertEqual(engine.removals.map { $0.1 }, [false])
        let rowsAfterStop = await vm.rows
        XCTAssertEqual(rowsAfterStop.first?.state, .stopped)
    }

    // MARK: Bulk actions

    func testBulkStartAppliesResumeToEveryID() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        var ids: [TorrentID] = []
        for _ in 0..<3 {
            ids.append(try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123"))
        }
        try await vm.start(ids: ids)
        for id in ids {
            XCTAssertEqual(engine.fakeTorrent(id)?.recordedCalls, ["resume"],
                           "bulk start must resume torrent \(id)")
        }
    }

    func testBulkStopSavesAndRemovesPerTorrent() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        var ids: [TorrentID] = []
        var torrents: [FakeTorrent] = []
        for _ in 0..<2 {
            let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
            ids.append(id)
            // Captured before the stop: removeTorrent drops the engine's
            // map entry, so post-stop lookups would be nil.
            guard let torrent = engine.fakeTorrent(id) else {
                XCTFail("the session has no torrent \(id)"); return
            }
            torrents.append(torrent)
        }
        try await vm.stop(ids: ids)
        for (id, torrent) in zip(ids, torrents) {
            XCTAssertEqual(torrent.recordedCalls, ["saveResumeData"],
                           "bulk stop must save torrent \(id)'s resume blob")
        }
        XCTAssertEqual(engine.removals.map { $0.0 }, ids,
                       "the engine must see every removal, in order")
        XCTAssertEqual(engine.removals.map { $0.1 }, [false, false],
                       "bulk stop never deletes files")
    }

    func testBulkPauseAppliesSetAutoManageFalseThenPausePerID() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        var ids: [TorrentID] = []
        for _ in 0..<2 {
            ids.append(try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123"))
        }
        try await vm.pause(ids: ids)
        for id in ids {
            XCTAssertEqual(engine.fakeTorrent(id)?.recordedCalls,
                           ["setAutoManage(false)", "pause"],
                           "bulk pause must apply the setAutoManage(false)-"
                           + "then-pause sequence to torrent \(id)")
        }
    }

    func testBulkRemoveDropsAllRowsAndRecordsAllRemovals() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        var ids: [TorrentID] = []
        for _ in 0..<3 {
            ids.append(try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123"))
        }
        let rowsBefore = await vm.rows
        XCTAssertEqual(rowsBefore.count, 3, "the rows must exist BEFORE the bulk remove")

        try await vm.remove(ids: ids, deleteFiles: true)

        let rowsAfter = await vm.rows
        XCTAssertTrue(rowsAfter.isEmpty, "every selected row must be gone, got \(rowsAfter.count)")
        let removedIDs = engine.removals.map { $0.0 }
        let removedFlags = engine.removals.map { $0.1 }
        XCTAssertEqual(removedIDs, ids,
                       "the engine must see every removal, in order")
        XCTAssertEqual(removedFlags, [true, true, true])
    }

    func testBulkRemoveDeleteFilesFalsePassesFalse() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        try await vm.remove(ids: [id], deleteFiles: false)
        XCTAssertEqual(engine.removals.map { $0.1 }, [false])
    }

    func testBulkEmptyIDListIsNoOp() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        try await vm.start(ids: [])
        try await vm.stop(ids: [])
        try await vm.pause(ids: [])
        try await vm.remove(ids: [], deleteFiles: true)
        XCTAssertTrue(engine.removals.isEmpty, "no removal may be recorded")
        XCTAssertEqual(engine.fakeTorrent(id)?.recordedCalls, [],
                       "no per-torrent call may be recorded")
    }

    func testBulkActionFailFastOnUnknownID() async throws {
        // Fail-fast contract: ids before the bogus one are applied; ids
        // after it are not processed.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let first = try await vm.addMagnet(link: "magnet:?xt=urn:btih:aaa")
        let second = try await vm.addMagnet(link: "magnet:?xt=urn:btih:bbb")
        let bogusID: TorrentID = "0123456789abcdef0123456789abcdef01234567"
        do {
            try await vm.start(ids: [first, bogusID, second])
            XCTFail("bulk start with a bogus id did not throw")
        } catch let error as TorrentListError {
            guard case .unknownTorrent(let threwID) = error else {
                XCTFail("wrong TorrentListError case: \(error)")
                return
            }
            XCTAssertEqual(threwID, bogusID)
        }
        XCTAssertEqual(engine.fakeTorrent(first)?.recordedCalls, ["resume"],
                       "the ids BEFORE the failure must be applied")
        XCTAssertEqual(engine.fakeTorrent(second)?.recordedCalls ?? [], [],
                       "the ids AFTER the failure must NOT be processed")
    }

    // MARK: Selection state

    // @MainActor so the synchronous setSelection(_:) calls are legal here.

    @MainActor
    func testSetSelectionPublishesTheSet() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let a = try await vm.addMagnet(link: "magnet:?xt=urn:btih:aaa")
        let b = try await vm.addMagnet(link: "magnet:?xt=urn:btih:bbb")
        var selection = await vm.selection
        XCTAssertTrue(selection.isEmpty)
        vm.setSelection([a, b])
        selection = await vm.selection
        XCTAssertEqual(selection, [a, b])
        vm.setSelection([a])
        selection = await vm.selection
        XCTAssertEqual(selection, [a])
    }

    @MainActor
    func testRemovePrunesSelection() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let a = try await vm.addMagnet(link: "magnet:?xt=urn:btih:aaa")
        let b = try await vm.addMagnet(link: "magnet:?xt=urn:btih:bbb")
        vm.setSelection([a, b])
        try await vm.remove(id: a, deleteFiles: false)
        let selection = await vm.selection
        XCTAssertEqual(selection, [b],
                       "the removed torrent must be pruned from the selection")
    }

    @MainActor
    func testBulkRemovePrunesSelection() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let a = try await vm.addMagnet(link: "magnet:?xt=urn:btih:aaa")
        let b = try await vm.addMagnet(link: "magnet:?xt=urn:btih:bbb")
        vm.setSelection([a, b])
        try await vm.remove(ids: [a, b], deleteFiles: false)
        let selection = await vm.selection
        XCTAssertTrue(selection.isEmpty,
                      "a bulk-removed selection must end empty")
    }

    @MainActor
    func testRefreshPrunesSelectionOfVanishedTorrent() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let a = try await vm.addMagnet(link: "magnet:?xt=urn:btih:aaa")
        let b = try await vm.addMagnet(link: "magnet:?xt=urn:btih:bbb")
        vm.setSelection([a, b])
        engine.forget(a)
        await vm.refreshStatuses()
        let selection = await vm.selection
        XCTAssertEqual(selection, [b],
                       "a vanished torrent must be pruned from the selection")
    }

    // MARK: Save-path provider

    func testConvenienceInitUsesConstantProvider() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        _ = try await vm.add(torrentData: Data("bytes".utf8))
        XCTAssertEqual(engine.addedSavePaths, [savePath],
                       "the convenience init must pass its savePath at add time")
    }

    func testAddRecordsProviderSavePathAtAddTime() async throws {
        let engine = FakeEngine()
        let dirA = URL(fileURLWithPath: "/tmp/lt-xctest-savepath-a")
        let vm = await TorrentListViewModel(engine: engine, savePathProvider: { dirA })
        _ = try await vm.add(torrentData: Data("bytes".utf8))
        XCTAssertEqual(engine.addedSavePaths, [dirA])
    }

    func testProviderEvaluatedAtAddTimeNeverCached() async throws {
        let engine = FakeEngine()
        let dirA = URL(fileURLWithPath: "/tmp/lt-xctest-provider-a")
        let dirB = URL(fileURLWithPath: "/tmp/lt-xctest-provider-b")
        let box = SavePathBox(dirA)
        let vm = await TorrentListViewModel(engine: engine, savePathProvider: { box.value })
        _ = try await vm.add(torrentData: Data("bytes".utf8))
        box.value = dirB
        _ = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        XCTAssertEqual(engine.addedSavePaths, [dirA, dirB],
                       "the provider must be evaluated at add time, never cached at init")
    }

    func testExplicitSavePathOverrideWinsOverProvider() async throws {
        let engine = FakeEngine()
        let dirA = URL(fileURLWithPath: "/tmp/lt-xctest-provider-a")
        let dirC = URL(fileURLWithPath: "/tmp/lt-xctest-override-c")
        let vm = await TorrentListViewModel(engine: engine, savePathProvider: { dirA })
        _ = try await vm.add(torrentData: Data("bytes".utf8), savePath: dirC)
        _ = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123", savePath: dirC)
        XCTAssertEqual(engine.addedSavePaths, [dirC, dirC],
                       "an explicit savePath: must win over the provider")
    }

    // MARK: Row save-path wiring (Reveal in Finder)

    func testAddSeedsRowSavePathOnBothAddPaths() async throws {
        // Rows carry the save path they were added with — "Reveal in
        // Finder" reads it off the row; a row without one would silently
        // disable that action.
        let engine = FakeEngine()
        let dirA = URL(fileURLWithPath: "/tmp/lt-xctest-row-a")
        let dirB = URL(fileURLWithPath: "/tmp/lt-xctest-row-b")
        let vm = await TorrentListViewModel(engine: engine, savePathProvider: { dirA })
        let fileID = try await vm.add(torrentData: Data("bytes".utf8))
        let magnetID = try await vm.addMagnet(
            link: "magnet:?xt=urn:btih:abc123", savePath: dirB)
        let rows = await vm.rows
        XCTAssertEqual(rows.first(where: { $0.id == fileID })?.savePath, dirA)
        XCTAssertEqual(
            rows.first(where: { $0.id == magnetID })?.savePath, dirB)
    }

    func testRefreshUpdatesRowSavePathFromStatus() async throws {
        // The engine stays the source of truth: refresh corrects the
        // append-time seed if the engine reports a different directory.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        // The append-time seed is the constant provider's path.
        let seededRows = await vm.rows
        XCTAssertEqual(seededRows.first?.savePath, savePath)
        // The first refresh pass adopts the status's.
        let reported = URL(fileURLWithPath: "/tmp/lt-xctest-row-reported")
        engine.fakeTorrent(id)?.setStatus(
            makeFakeStatus(name: "n", savePath: reported))
        await vm.refreshStatuses()
        let refreshedRows = await vm.rows
        XCTAssertEqual(refreshedRows.first?.savePath, reported)
    }

    // MARK: Event wake-up + polling timer

    @MainActor
    func testEngineEventWakeUpRefreshesRowWithoutManualRefresh() async throws {
        // The attach() handler must trigger a refresh when the engine
        // delivers an event — no manual refreshStatuses() call here.
        // FakeEngine.deliverEvent stands in for the real alert loop.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        await vm.attach()
        let id = try await vm.add(torrentData: Data("bytes".utf8))

        let rowsBeforeEvent = vm.rows
        XCTAssertEqual(rowsBeforeEvent.count, 1)
        XCTAssertEqual(rowsBeforeEvent.first?.name, "", "precondition: fresh row")
        XCTAssertNil(rowsBeforeEvent.first?.state, "precondition: fresh row")

        engine.fakeTorrent(id)?.setStatus(
            makeFakeStatus(name: "wakeup", progress: 0.25, state: .downloading))

        engine.deliverEvent(.torrentAdded(id: id))

        var refreshed = false
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if vm.rows.first?.name == "wakeup" {
                refreshed = true
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(refreshed,
                      "the attach()-registered event handler must wake a "
                      + "refresh pass without any manual refreshStatuses() "
                      + "call (the row is the proof)")
        let rows = vm.rows
        XCTAssertEqual(rows.first?.name, "wakeup")
        XCTAssertEqual(rows.first?.progress, 0.25)
        XCTAssertEqual(rows.first?.state, .downloading)
    }

    // MARK: - Refresh/add race
    //
    // refreshStatuses() rebuilds `rows` wholesale and assigns last, so a
    // row appended while the pass is suspended is silently squashed — and
    // later passes only iterate `rows`, making the loss permanent. These
    // tests pin the race with the SuspensionGate seams.

    /// Bounded-poll helper: fails the test if `condition` never holds.
    private func waitUntil(
        _ condition: () -> Bool, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail(message, file: file, line: line)
    }

    @MainActor
    func testRowAddedWhileRefreshPassInFlightIsNotDropped() async throws {
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        for i in 1...3 {
            _ = try await vm.add(torrentData: Data("seed-\(i)".utf8))
        }
        let gate = SuspensionGate()
        defer { gate.release() }
        for i in 1...3 {
            engine.fakeTorrent("fake-\(i)")?.setStatusGate(gate)
        }
        let pass = Task { await vm.refreshStatuses() }
        await waitUntil({ gate.hasEntered },
                        "precondition: the refresh pass must suspend inside status()")
        let newID = try await vm.addMagnet(link: "magnet:?xt=urn:btih:cafebabe")
        XCTAssertEqual(vm.rows.count, 4, "precondition: the append happened")
        gate.release()
        await pass.value
        XCTAssertEqual(vm.rows.count, 4,
                       "the row appended mid-pass must survive the pass — "
                       + "the vanished-magnet bug (wholesale assignment squash)")
        XCTAssertTrue(vm.rows.contains { $0.id == newID })
        await vm.refreshStatuses()
        XCTAssertEqual(vm.rows.count, 4)
        XCTAssertTrue(vm.rows.contains { $0.id == newID })
    }

    @MainActor
    func testRowAddedBetweenSnapshotAndMergeSurvivesThePass() async throws {
        // The add lands while the pass is suspended inside torrents(). The
        // pass-start row capture must precede the snapshot await so a row
        // added after the snapshot isn't judged by that snapshot's silence.
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        for i in 1...3 {
            _ = try await vm.add(torrentData: Data("seed-\(i)".utf8))
        }
        let gate = SuspensionGate()
        defer { gate.release() }
        engine.setSnapshotGate(gate)
        let pass = Task { await vm.refreshStatuses() }
        await waitUntil({ gate.hasEntered },
                        "precondition: torrents() must suspend after its snapshot")
        let newID = try await vm.addMagnet(link: "magnet:?xt=urn:btih:deadbeef")
        XCTAssertEqual(vm.rows.count, 4, "precondition: the append happened")
        gate.release()
        await pass.value
        XCTAssertEqual(vm.rows.count, 4,
                       "a row added after the snapshot must not be dropped by "
                       + "that snapshot's membership check — the vanished-magnet "
                       + "bug (stale-snapshot drop)")
        XCTAssertTrue(vm.rows.contains { $0.id == newID })
    }

    @MainActor
    func testTorrentRemovedDuringRefreshPassIsNotResurrected() async throws {
        // Mirror-image hazard: a torrent removed mid-pass was still in the
        // pass's stale snapshot, so a wholesale assignment re-inserts its
        // row — a zombie. The merge only updates rows still present.
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        for i in 1...3 {
            _ = try await vm.add(torrentData: Data("seed-\(i)".utf8))
        }
        let gate = SuspensionGate()
        defer { gate.release() }
        for i in 1...3 {
            engine.fakeTorrent("fake-\(i)")?.setStatusGate(gate)
        }
        let pass = Task { await vm.refreshStatuses() }
        await waitUntil({ gate.hasEntered },
                        "precondition: the refresh pass must suspend inside status()")
        let victimID: TorrentID = "fake-2"
        try await vm.remove(id: victimID, deleteFiles: false)
        XCTAssertEqual(vm.rows.count, 2, "precondition: the removal happened")
        gate.release()
        await pass.value
        XCTAssertEqual(vm.rows.count, 2,
                       "a torrent removed mid-pass must not be resurrected by "
                       + "the pass's stale snapshot")
        XCTAssertFalse(vm.rows.contains { $0.id == victimID })
    }

    // MARK: Stopped-row refresh guards

    @MainActor
    func testStoppedRowIsNotOverwrittenByStaleInFlightStatus() async throws {
        // Stopped guard (a): a status fetched before the stop landed must
        // not overwrite the row's .stopped state. The pass suspends inside
        // status(); the stop completes; the gate releases with the
        // pre-stop status in hand.
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        let torrent = engine.fakeTorrent(id)
        torrent?.setStatus(makeFakeStatus(name: "test1", progress: 0.5,
                                          state: .downloading))
        await vm.refreshStatuses()
        XCTAssertEqual(vm.rows.first?.state, .downloading,
                       "precondition: the row is observed downloading")

        let gate = SuspensionGate()
        defer { gate.release() }
        torrent?.setStatusGate(gate)
        let pass = Task { await vm.refreshStatuses() }
        await waitUntil({ gate.hasEntered },
                        "precondition: the refresh pass must suspend inside status()")

        try await vm.stop(id: id)
        XCTAssertEqual(vm.rows.first?.state, .stopped,
                       "precondition: the stop landed mid-pass")

        gate.release()
        await pass.value

        let rows = await vm.rows
        XCTAssertEqual(rows.count, 1, "the stopped row survives the pass")
        XCTAssertEqual(rows.first?.state, .stopped,
                       "stale in-flight status must not overwrite .stopped "
                       + "(stopped guard (a))")
        XCTAssertEqual(rows.first?.name, "test1",
                       "the pre-stop facts remain (the stale status was skipped)")
    }

    @MainActor
    func testRemoveOnStoppedRowSkipsEngineCall() async throws {
        // A stopped row has no engine membership, so remove skips the engine
        // call and still drops the row. deleteFiles=true also skips the
        // engine — documented limitation: the files stay on disk (recovery
        // = Start, then Remove & Delete Files).
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)

        let id = try await vm.add(torrentData: Data("bytes".utf8))
        try await vm.stop(id: id) // row -> .stopped; ONE recorded removal
        XCTAssertEqual(engine.removals.count, 1, "precondition: stop removed it")

        try await vm.remove(id: id, deleteFiles: false)
        XCTAssertEqual(engine.removals.count, 1,
                       "remove on a stopped row must NOT call the engine "
                       + "(no membership to remove)")
        XCTAssertTrue(vm.rows.isEmpty, "the row is still dropped")

        let id2 = try await vm.add(torrentData: Data("bytes2".utf8))
        try await vm.stop(id: id2)
        let removalsBefore = engine.removals.count
        try await vm.remove(id: id2, deleteFiles: true)
        XCTAssertEqual(engine.removals.count, removalsBefore,
                       "deleteFiles on a stopped row still skips the engine "
                       + "(documented limitation)")
        XCTAssertTrue(vm.rows.isEmpty)
    }

    @MainActor
    func testPollingTimerFiresRefreshWithoutManualCall() async throws {
        // startPolling()'s ~1 s timer must fire refresh passes on its own —
        // no manual refresh call anywhere in this test.
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        XCTAssertEqual(vm.rows.first?.name, "")
        engine.fakeTorrent(id)?.setStatus(
            makeFakeStatus(name: "timed", progress: 0.5, state: .downloading))

        vm.startPolling()
        var refreshed = false
        let deadline = Date().addingTimeInterval(3.5)
        while Date() < deadline {
            if vm.rows.first?.name == "timed" {
                refreshed = true
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        vm.stopPolling()
        XCTAssertTrue(refreshed,
                      "the startPolling() timer must fire refreshStatuses() "
                      + "on its own — no manual refresh was called")
        XCTAssertEqual(vm.rows.first?.state, .downloading)
    }

    // MARK: - Idle-CPU gating
    //
    // Pins for the view model's idle-CPU work: the refresh merge's equality
    // gate (an unchanged pass must not emit objectWillChange), the poll-gate
    // predicate's truth table, and arm/disarm through the public surface.
    // Only the gate's decision is asserted, never timer timing.

    @MainActor
    func testUnchangedRefreshEmitsNoObjectWillChange() async throws {
        // A changed refresh emits, an identical one emits nothing, a further
        // change emits again — an ungated assignment would churn every
        // observing view once per tick.
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        var emissions = 0
        let cancellable = vm.objectWillChange.sink { emissions += 1 }
        defer { cancellable.cancel() }

        engine.fakeTorrent(id)?.setStatus(
            makeFakeStatus(name: "n", progress: 0.5, state: .downloading))
        await vm.refreshStatuses()
        XCTAssertGreaterThan(emissions, 0,
                             "a refresh that changed the rows must emit")

        emissions = 0
        await vm.refreshStatuses()
        XCTAssertEqual(emissions, 0,
                       "an unchanged refresh must NOT emit objectWillChange — "
                       + "the equality gate (merged != rows)")

        engine.fakeTorrent(id)?.setStatus(
            makeFakeStatus(name: "n2", progress: 0.75, state: .downloading))
        await vm.refreshStatuses()
        XCTAssertGreaterThan(emissions, 0,
                             "a changed refresh after an unchanged one must emit again")
    }

    @MainActor
    func testSelectionPruningEmitsOnlyWhenTheSelectionChanges() async throws {
        // @Published fires willSet on every set, equal or not — an unchanged
        // pass with a fully-alive selection must stay silent.
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        engine.fakeTorrent(id)?.setStatus(makeFakeStatus(name: "n"))
        await vm.refreshStatuses()
        vm.setSelection([id])
        var emissions = 0
        let cancellable = vm.objectWillChange.sink { emissions += 1 }
        defer { cancellable.cancel() }
        await vm.refreshStatuses()
        XCTAssertEqual(emissions, 0,
                       "an unchanged pass must not emit for the selection prune either")
        engine.forget(id)
        await vm.refreshStatuses()
        XCTAssertGreaterThan(emissions, 0,
                             "a real selection prune must emit")
        XCTAssertTrue(vm.selection.isEmpty)
    }

    @MainActor
    func testPollGatePredicateOverRowStates() async throws {
        // Gate truth table: empty off; all-paused off; all-stopped off (no
        // engine presence); active/queued/unknown on — queued must stay on
        // or libtorrent's promotion chain starves.
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        XCTAssertFalse(vm.pollNeedsToRun, "empty library: gate OFF")

        let id = try await vm.add(torrentData: Data("bytes".utf8))
        XCTAssertTrue(vm.pollNeedsToRun,
                      "fresh row (nil state = unknown): gate ON")

        let torrent = engine.fakeTorrent(id)
        for state in [TorrentState.paused, .downloading, .seeding, .queued] {
            torrent?.setStatus(makeFakeStatus(name: "n", state: state))
            await vm.refreshStatuses()
            if state == .paused {
                XCTAssertFalse(vm.pollNeedsToRun,
                               "all rows .paused (held in the engine): gate OFF")
            } else {
                XCTAssertTrue(vm.pollNeedsToRun,
                              "a \(state) row: gate ON")
            }
        }
        for state in [TorrentState.checking, .checkingResumeData,
                      .fetchingMetadata, .allocating, .moving] {
            torrent?.setStatus(makeFakeStatus(name: "n", state: state))
            await vm.refreshStatuses()
            XCTAssertTrue(vm.pollNeedsToRun,
                          "the active state \(state) must keep the gate ON")
            XCTAssertTrue(state.isActive,
                          "precondition: \(state) is isActive")
        }
        torrent?.setStatus(makeFakeStatus(name: "n", state: .downloading))
        await vm.refreshStatuses()
        vm.setNameFilter("no-such-name-matches-this")
        XCTAssertTrue(vm.visibleRows.isEmpty, "precondition: the filter hides everything")
        XCTAssertTrue(vm.pollNeedsToRun,
                      "the gate reads rows (FULL library), never visibleRows")

        // Observed last on purpose: the fake keeps the torrent in the
        // session, but a real stopped row is never in the engine snapshot
        // (stopped guard (a)); the dedicated stopped-row tests cover the
        // real shape.
        torrent?.setStatus(makeFakeStatus(name: "n", state: .stopped))
        await vm.refreshStatuses()
        XCTAssertFalse(vm.pollNeedsToRun,
                       "all rows .stopped (2026-12-27 addition): gate OFF")
    }

    @MainActor
    func testPollGateStoppedRowHoldsGateOff() async throws {
        // The stopped leg end-to-end through the real stop() path: the gate
        // switches OFF, and refresh passes neither drop the row nor re-arm
        // the gate.
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        vm.startPolling()

        let id = try await vm.add(torrentData: Data("bytes".utf8))
        XCTAssertTrue(vm.isPolling, "fresh row: gate ON")

        engine.fakeTorrent(id)?.setStatus(
            makeFakeStatus(name: "n", state: .downloading))
        await vm.refreshStatuses()
        XCTAssertTrue(vm.isPolling, "a downloading row: gate ON")

        try await vm.stop(id: id)
        XCTAssertFalse(vm.isPolling,
                       "the stopped row: the timer cancels itself (static row)")

        await vm.refreshStatuses()
        await vm.refreshStatuses()
        XCTAssertFalse(vm.isPolling, "a stopped row must not re-arm the gate")
        let rows = await vm.rows
        XCTAssertEqual(rows.count, 1, "the stopped row SURVIVES refresh passes")
        XCTAssertEqual(rows.first?.state, .stopped)
        vm.stopPolling() // teardown hygiene (idempotent)
    }

    @MainActor
    func testStartPollingArmsTimerOnlyWhenLibraryNeedsIt() async throws {
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        vm.startPolling()
        XCTAssertFalse(vm.isPolling, "empty library: startPolling arms NO timer")

        let id = try await vm.add(torrentData: Data("bytes".utf8))
        XCTAssertTrue(vm.isPolling,
                      "an add into an idle library re-arms the gate (appendRow)")

        let torrent = engine.fakeTorrent(id)
        torrent?.setStatus(makeFakeStatus(name: "n", state: .paused))
        await vm.refreshStatuses()
        XCTAssertFalse(vm.isPolling,
                       "the last held row observed: the timer cancels itself "
                       + "(the stopped-row leg is the dedicated "
                       + "testPollGateStoppedRowHoldsGateOff)")

        torrent?.setStatus(makeFakeStatus(name: "n", state: .downloading))
        await vm.refreshStatuses()
        XCTAssertTrue(vm.isPolling,
                      "an active row observed again: the gate re-arms")

        torrent?.setStatus(makeFakeStatus(name: "n", state: .paused))
        await vm.refreshStatuses()
        XCTAssertFalse(vm.isPolling, "precondition: idle again")
        try await vm.remove(id: id, deleteFiles: false)
        XCTAssertFalse(vm.isPolling, "remove re-evaluates the gate (empty: OFF)")
        vm.stopPolling() // teardown hygiene (idempotent)
    }

    func testAlertDrainIntervalIs200Milliseconds() {
        XCTAssertEqual(LibTorrentEngine.alertTimerInterval, 0.2,
                       "the alert-drain timer must run at 200 ms — the "
                       + "requirement's new cadence (was 100 ms)")
    }
}

/// A lock-guarded URL box: the test flips the value between adds while the
/// @MainActor provider closure reads it at add time.
final class SavePathBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: URL

    init(_ url: URL) { stored = url }

    var value: URL {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}