import Combine
import XCTest
@testable import LittleTorrent

// The view model's PURE logic — the unknown-id guards, the mutation
// orderings, row bookkeeping, and the refresh pass's membership/
// status-throw behavior — driven against the in-memory FakeEngine (no
// libtorrent, no bridge, no window).
//
// The mutation orderings pinned here: stop(id) is the APP-LEVEL Stopped
// (saveResumeData THEN removeTorrent(deleteFiles: false); the row shows
// .stopped), and pause(id) is setAutoManage(false) THEN pause(). The
// pause ORDER is load-bearing: a bare pause leaves auto_managed set, the
// torrent reads .queued, and the auto-manager un-pauses it. The stop
// ordering is proven by a two-sided failure pair: refuse-on-save-failure
// (no removal recorded) + blob-safe-on-removal-failure (save recorded) —
// a remove-first mutation fails one of them.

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
            // The guard carries the id it was addressed with — the
            // executor/AE layers surface exactly this.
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
        // stop(id) = APP-LEVEL Stopped — saveResumeData() THEN
        // removeTorrent(id:, deleteFiles: false). The blob save is
        // recorded on the torrent, the removal on the engine; the ORDER
        // is proven by the two failure-path tests below (a remove-first
        // mutation records a removal even when the save fails).
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        // Observed first, so the row's post-stop facts are a real
        // transition (not a fresh-row default).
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
        // REFUSE, DO NOT REMOVE: a failed saveResumeData THROWS and
        // NOTHING is removed — removing without the save would silently
        // lose every piece downloaded since the last blob. This is also
        // the ORDER proof's first side: a remove-first mutation would
        // record a removal here.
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
            // The engine's error surfaces UNTOUCHED — the view model
            // never wraps engine-implementation errors.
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
        // The order proof's second side: the removal failing AFTER a
        // successful save also throws — with the blob safely saved and
        // the torrent still in the engine (retry-safe). The row is NOT
        // .stopped (the throw precedes the row write).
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
        // Stop on an already-stopped row: no engine calls, no extra
        // removal, no throw — the row stays .stopped (the UI disables the
        // button there; the programmatic path answers success).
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
        // The fresh row carries RAW FACTS only: empty name, nil state
        // (presentation is derived elsewhere).
        XCTAssertEqual(rows.first?.name, "")
        XCTAssertNil(rows.first?.state)
        XCTAssertEqual(rows.first?.progress, 0.0)
        // The data reached the engine untouched (the view model neither
        // wraps nor re-encodes it).
        XCTAssertEqual(engine.addedData, [bytes])
    }

    func testAddFailureCreatesNoRow() async {
        // Guards the vacuity where a row is created BEFORE the add
        // succeeds.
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
        // The row exists immediately with an EMPTY name (metadata not
        // fetched); the name arrives at a refresh once the status
        // carries it — no network, no engine behavior assumed.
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
        // The row must exist BEFORE the remove, or "row gone" proves nothing.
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
        // The refresh pass carries the rate/peer facts from TorrentStatus
        // onto the row — the same pass that carries name/progress/state
        // (no separate polling path). Distinct non-zero values per field:
        // a swapped mapping (e.g. downloadRate <-> uploadRate, peerCount
        // <-> seedCount) fails the assertions by value.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        // A fresh row (before any refresh) carries the honest-zero
        // defaults — the "not polled yet" side.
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

        // The next pass re-reads: a rate that drops to 0 (paused/finished)
        // is OBSERVABLE — the row is rebuilt wholesale each pass.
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
        // A torrent gone from the session snapshot drops its row — the
        // membership check is the remover (there is deliberately no
        // torrentRemoved event).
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
        // A status() throw on a torrent STILL IN the session snapshot
        // leaves the row UNCHANGED — the transient re-appearance the
        // AE-path scenarios' bounded polls tolerate (the remove-vs-
        // refresh race). A later pass, once the torrent is gone from
        // the session, drops it.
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
        // pause(id) is setAutoManage(false) THEN pause(), in that order.
        // A bare pause leaves auto_managed set, the torrent reads .queued,
        // and the auto-manager is entitled to un-pause it; clearing
        // auto-manage first makes the pause stick and read .paused. The
        // recorded call log is the proof — a mutation that dropped the
        // setAutoManage preamble fails this by name. Pause keeps engine
        // membership — NO removal is recorded.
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
        // Same unknown-id contract as start/stop: the error carries the
        // id it was addressed with.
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
        // forceStart(id) is setAutoManage(false) THEN resume(), in that
        // order — the composition standing in for libtorrent 2.x's REMOVED
        // force_start handle method ("not auto-managed and not paused",
        // per the vendored simulation suite's force_started test). The
        // auto-manage-first order is load-bearing and the recorded call
        // log is the proof: resuming before clearing auto-manage leaves an
        // over-limit torrent active AND auto-managed for a window — the
        // queue manager's next recalculation could gracefully pause it,
        // silently undoing the force. Force start KEEPS engine membership
        // — NO removal is recorded (Stop is the only removal path).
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
        // Same unknown-id contract as start/stop/pause: the error carries
        // the id it was addressed with.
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
        // The bulk contract: EVERY torrent's recorded log carries the
        // force-start sequence — a mutation that applied it to only the
        // first id fails this by name.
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
        // moveToTop(id) is the frozen protocol's own relative move —
        // moveQueuePosition(.top), the engine's bridge to libtorrent's
        // queue_position_top(). The recorded call log is the proof: a
        // mutation that sent .up / .bottom / setQueuePosition instead of
        // .top fails by name. Engine membership is KEPT (the move reorders
        // the wait queue; nothing leaves the session) — NO removal is
        // recorded, the same membership pin forceStart carries.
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
        // Same unknown-id contract as start/stop/pause/forceStart: the
        // error carries the id it was addressed with.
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
        // The bulk contract: EVERY torrent's recorded log carries the
        // top-move — a mutation that moved only the first id fails this
        // by name.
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
        // A freshly added (auto-managed) torrent reads `.queued` (the
        // fake's default status). Pause is AVAILABLE on it (a queued
        // torrent is pauseable: Pause takes it out of the queue
        // manager's hands), and pause(id) applies
        // setAutoManage(false)+pause so the hold sticks. (The REAL
        // libtorrent half — a paused, non-auto-managed torrent reads
        // .paused and is never promoted — is the `library` scenario's
        // pause-canary.)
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
        // Stop means "leave the engine" — meaningful on a PAUSED row.
        // End to end: a .paused row shows stopEnabled TRUE, and stop(id)
        // applies the app-level sequence (saveResumeData +
        // removeTorrent), landing the row on .stopped.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        // The paused shape libtorrent actually produces for a held torrent:
        // paused && NOT auto-managed (mapStatus: paused+autoManaged would
        // read .queued instead).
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
        // Three torrents, one bulk start: EVERY torrent's recorded log must
        // carry "resume" — a mutation that applied start to only the first
        // id fails this by name.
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
        // The app-level stop sequence holds for EVERY torrent of a bulk
        // stop — not just the first: each torrent's blob is saved, and the
        // engine sees every removal with deleteFiles: false, in order.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        var ids: [TorrentID] = []
        var torrents: [FakeTorrent] = []
        for _ in 0..<2 {
            let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
            ids.append(id)
            // The references are captured BEFORE the stop: removeTorrent
            // drops the engine's map entry, so post-stop lookups would be
            // nil (the FakeTorrent objects live on — their logs are the
            // proof).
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
        // The pause sequence holds for EVERY torrent of a bulk pause —
        // not just the first.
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
        // Bulk remove with deleteFiles: every removal is recorded with the
        // flag, and every row is gone. A mutation that removed only the
        // first id fails the row/removal-count assertions by name.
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
        // The empty selection is a successful no-op — no engine calls, no
        // throw (the view can hand the bulk methods the selection as-is).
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
        // Mixed validity: [valid, bogus, valid2]. The bulk action is
        // fail-fast — the FIRST id is applied, the bogus id throws
        // unknownTorrent, and the THIRD id is NOT processed. (Documented
        // contract of start(ids:)/stop(ids:)/pause(ids:)/remove(ids:).)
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

    // These tests are @MainActor so the synchronous `setSelection(_:)` call
    // is legal from the test body (the view model is @MainActor; the async
    // addMagnet/remove awaits still hop correctly).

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
        // Removing a selected torrent must drop it from the selection —
        // otherwise a stale id would linger for a later bulk action.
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
        // A torrent that vanishes at a refresh pass drops its row AND its
        // selection entry.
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
        // The convenience path: init(engine:savePath:) maps to a CONSTANT
        // provider.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        _ = try await vm.add(torrentData: Data("bytes".utf8))
        XCTAssertEqual(engine.addedSavePaths, [savePath],
                       "the convenience init must pass its savePath at add time")
    }

    func testAddRecordsProviderSavePathAtAddTime() async throws {
        // The provider is evaluated INSIDE add at add time and the value
        // reaches the engine as TorrentAddOptions.savePath (FakeEngine's
        // one recorded field).
        let engine = FakeEngine()
        let dirA = URL(fileURLWithPath: "/tmp/lt-xctest-savepath-a")
        let vm = await TorrentListViewModel(engine: engine, savePathProvider: { dirA })
        _ = try await vm.add(torrentData: Data("bytes".utf8))
        XCTAssertEqual(engine.addedSavePaths, [dirA])
    }

    func testProviderEvaluatedAtAddTimeNeverCached() async throws {
        // A provider cached at init would record [dirA, dirA]; the live
        // provider records [dirA, dirB]. The backing value is mutated
        // BETWEEN the adds — the proof is the second add's recorded path.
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
        // An explicit `savePath:` argument beats the provider on BOTH
        // add paths — the provider's dirA must never be recorded while
        // an override is given.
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
        // Every appended row carries the save path it was added with —
        // the provider's value on `add`, the explicit override on
        // `addMagnet` (the same TorrentAddOptions.savePath the engine
        // received; "Reveal in Finder" addresses rows off this
        // field). A row appended without one would silently disable the
        // menu/toolbar action for it.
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
        // The refresh pass re-reads the row's save path from the frozen
        // TorrentStatus.savePath — the engine stays the source of truth
        // (the append-time seed is corrected if the engine ever reports a
        // different directory). A wiring-blind refresh would leave the
        // stale seed and fail here.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        // The append-time seed is the constant provider's path ...
        let seededRows = await vm.rows
        XCTAssertEqual(seededRows.first?.savePath, savePath)
        // ... and the first refresh pass adopts the status's.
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
        // The handler attach() registers must TRIGGER a refresh pass when
        // the engine delivers an event — no refreshStatuses() call
        // anywhere in this test. FakeEngine.deliverEvent stands in for the
        // real alert loop's main-actor delivery; the REAL delivery side
        // (libtorrent's 200 ms alert loop posting torrentAdded and hopping
        // to @MainActor) stays in the `alerts` selftest scenario.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        await vm.attach()
        let id = try await vm.add(torrentData: Data("bytes".utf8))

        // The session now holds the torrent's facts, but the row is still
        // FRESH (empty name, nil state) — no refresh has run. Precondition
        // asserted: without it the wake-up could pass on a row that was
        // already populated.
        let rowsBeforeEvent = vm.rows
        XCTAssertEqual(rowsBeforeEvent.count, 1)
        XCTAssertEqual(rowsBeforeEvent.first?.name, "", "precondition: fresh row")
        XCTAssertNil(rowsBeforeEvent.first?.state, "precondition: fresh row")

        // The session's status becomes observable; ONLY the event can now
        // carry that fact into the row.
        engine.fakeTorrent(id)?.setStatus(
            makeFakeStatus(name: "wakeup", progress: 0.25, state: .downloading))

        // Delivery on the main actor (deliverEvent is @MainActor and calls
        // the registered handler synchronously); the handler's refresh hops
        // back through a Task, hence the bounded poll below.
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
    // refreshStatuses() rebuilds `rows` wholesale from its own pass-start
    // captures and assigns last — a row appended by a concurrent add
    // WHILE the pass is suspended at an engine await is silently squashed
    // by that assignment, and because later passes only ever iterate
    // `rows`, the loss is permanent until relaunch (library restore
    // re-adds it). The three tests below pin the race deterministically
    // with the SuspensionGate seams (FakeEngine.swift): each FAILS
    // against a wholesale-assignment implementation.

    /// Bounded-poll helper: wait until `condition` holds (the gate seams are
    /// reached), failing the test on timeout. Same poll shape as the
    /// wake-up/timer tests; the bound is only hit when the seam is never
    /// reached (which would mean the refresh pass never started).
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
        // Interleaving A: the add lands while the pass is suspended
        // inside a status() call. A wholesale-assignment pass would
        // squash the freshly appended row.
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
        // The add lands MID-PASS: the row appears...
        let newID = try await vm.addMagnet(link: "magnet:?xt=urn:btih:cafebabe")
        XCTAssertEqual(vm.rows.count, 4, "precondition: the append happened")
        // ...and the pass, resuming with its stale captures, must NOT squash it.
        gate.release()
        await pass.value
        XCTAssertEqual(vm.rows.count, 4,
                       "the row appended mid-pass must survive the pass — "
                       + "the vanished-magnet bug (wholesale assignment squash)")
        XCTAssertTrue(vm.rows.contains { $0.id == newID })
        // The next pass neither drops nor duplicates it.
        await vm.refreshStatuses()
        XCTAssertEqual(vm.rows.count, 4)
        XCTAssertTrue(vm.rows.contains { $0.id == newID })
    }

    @MainActor
    func testRowAddedBetweenSnapshotAndMergeSurvivesThePass() async throws {
        // Interleaving B: the add lands while the pass is suspended
        // INSIDE torrents() — the snapshot was already taken (predating
        // the add) and the pass resumes holding it. The pass-start row
        // capture must precede the snapshot await so a row added after
        // the snapshot is never judged by that snapshot's silence.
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
        // The mirror-image hazard of the SAME wholesale assignment: a
        // torrent removed while the pass is in flight was still in the
        // pass's (stale) snapshot, so a wholesale final assignment
        // re-inserts its row — a zombie until the next pass drops it.
        // The merge only updates rows that are still present.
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
        // Stopped guard (a) — refreshStatuses phase 2: a pass that fetched
        // a torrent's status BEFORE the user's stop landed must NOT let
        // that stale status overwrite the row's `.stopped` state. The
        // interleaving, deterministically: the pass suspends inside
        // status() (the gate); the stop runs to completion (row ->
        // .stopped, torrent removed from the engine); the gate releases;
        // the pass resumes holding the PRE-stop status. The merge skips
        // the update for a `.stopped` merged row — the row keeps its
        // app-level state. (Guard (b) — a row stopped at PASS START,
        // absent from the snapshot — is testPollGateStoppedRowHoldsGateOff
        // and the stopped-row survival legs below.)
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        let torrent = engine.fakeTorrent(id)
        torrent?.setStatus(makeFakeStatus(name: "test1", progress: 0.5,
                                          state: .downloading))
        await vm.refreshStatuses()
        XCTAssertEqual(vm.rows.first?.state, .downloading,
                       "precondition: the row is observed downloading")

        // Arm the gate: the next pass suspends inside status() (phase 1).
        let gate = SuspensionGate()
        defer { gate.release() }
        torrent?.setStatusGate(gate)
        let pass = Task { await vm.refreshStatuses() }
        await waitUntil({ gate.hasEntered },
                        "precondition: the refresh pass must suspend inside status()")

        // The stop lands WHILE the pass is suspended: row -> .stopped,
        // the torrent leaves the engine, the blob is saved.
        try await vm.stop(id: id)
        XCTAssertEqual(vm.rows.first?.state, .stopped,
                       "precondition: the stop landed mid-pass")

        gate.release()
        await pass.value

        // The pass's phase-1 status (.downloading, fetched pre-stop) must
        // NOT have overwritten the row — and must NOT have dropped it
        // either (the snapshot still holds the torrent; the row is
        // stopped, so the merge's stopped guard skips the update).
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
        // A stopped row has NO engine membership — remove skips the engine
        // call (it would throw torrentNotFound) and still drops the row
        // (and, with a store, the record + blob — the library tests pin
        // that half). The deleteFiles=true leg ALSO skips the engine: the
        // documented limitation (enumerating the files needs the metadata
        // Stop released; reported on stderr, recovery = Start -> Remove &
        // Delete Files).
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

        // The deleteFiles=true leg: same engine skip (documented
        // limitation — the files stay on disk).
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
        // startPolling()'s ~1 s timer must actually fire a refresh pass —
        // startPolling() and then NO manual refresh call anywhere.
        // stopPolling() after a live timer covers the teardown-crash half.
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        // Precondition: the row is fresh; only the timer can populate it.
        XCTAssertEqual(vm.rows.first?.name, "")
        engine.fakeTorrent(id)?.setStatus(
            makeFakeStatus(name: "timed", progress: 0.5, state: .downloading))

        vm.startPolling()
        var refreshed = false
        // The timer interval is ~1 s; the bound gives it three ticks of
        // margin. The bound is only hit when the timer never fires (a
        // mutation that stops scheduling it fails HERE, by name).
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
    // Three pins for the view model's half of the idle-CPU work:
    //  1. the refresh merge's EQUALITY GATE — an unchanged pass must emit
    //     NO objectWillChange (an ungated `rows = merged` assignment
    //     churns every observing view once per tick);
    //  2. the poll-gate PREDICATE — the exact row-state truth table
    //     (empty off; all-held — paused OR stopped — off;
    //     active/queued/unknown on; the stopped leg is additionally
    //     pinned end-to-end through the real stop() path by
    //     testPollGateStoppedRowHoldsGateOff);
    //  3. the gate's ARM/DISARM behavior through the public surface
    //     (startPolling + refreshStatuses) — the gate's DECISION, never
    //     timer timing (the house rule).
    // Plus the engine-side cadence constant pin (200 ms) — reading the
    // static never touches the bridge, so no session is needed here.

    @MainActor
    func testUnchangedRefreshEmitsNoObjectWillChange() async throws {
        // The equality gate's two halves in one pass: a CHANGED refresh
        // emits, the NEXT identical refresh emits NOTHING, and a further
        // change emits again. The counter sits on objectWillChange — the
        // publisher every SwiftUI view re-renders for — so an ungated
        // `rows = merged` assignment fails the middle assertion by name.
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        var emissions = 0
        let cancellable = vm.objectWillChange.sink { emissions += 1 }
        defer { cancellable.cancel() }

        // Changed pass: the fresh (nil-state) row gains facts.
        engine.fakeTorrent(id)?.setStatus(
            makeFakeStatus(name: "n", progress: 0.5, state: .downloading))
        await vm.refreshStatuses()
        XCTAssertGreaterThan(emissions, 0,
                             "a refresh that changed the rows must emit")

        // IDENTICAL pass: the gate must skip the assignment entirely.
        emissions = 0
        await vm.refreshStatuses()
        XCTAssertEqual(emissions, 0,
                       "an unchanged refresh must NOT emit objectWillChange — "
                       + "the equality gate (merged != rows)")

        // Changed again: the gate gates, it does not disable.
        engine.fakeTorrent(id)?.setStatus(
            makeFakeStatus(name: "n2", progress: 0.75, state: .downloading))
        await vm.refreshStatuses()
        XCTAssertGreaterThan(emissions, 0,
                             "a changed refresh after an unchanged one must emit again")
    }

    @MainActor
    func testSelectionPruningEmitsOnlyWhenTheSelectionChanges() async throws {
        // The selection prune is equality-gated the same way: @Published
        // fires willSet on EVERY set, equal or not — an unchanged pass with
        // a fully-alive selection must stay silent.
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        engine.fakeTorrent(id)?.setStatus(makeFakeStatus(name: "n"))
        await vm.refreshStatuses()
        vm.setSelection([id])
        var emissions = 0
        let cancellable = vm.objectWillChange.sink { emissions += 1 }
        defer { cancellable.cancel() }
        // Unchanged pass, selection fully alive: pruned == selection -> no
        // assignment -> no emission.
        await vm.refreshStatuses()
        XCTAssertEqual(emissions, 0,
                       "an unchanged pass must not emit for the selection prune either")
        // The torrent vanishes: the prune CHANGES -> exactly the drop emits.
        engine.forget(id)
        await vm.refreshStatuses()
        XCTAssertGreaterThan(emissions, 0,
                             "a real selection prune must emit")
        XCTAssertTrue(vm.selection.isEmpty)
    }

    @MainActor
    func testPollGatePredicateOverRowStates() async throws {
        // The gate's truth table over the row-state facts
        // (TorrentListViewModel.pollNeedsToRun's doc):
        //  - empty library: OFF;
        //  - every row .paused (paused AND not auto-managed, which
        //    libtorrent's queue manager never starts): OFF — the idle win;
        //  - every row .stopped (the app-level state — NO engine
        //    presence, a static row until the user Starts it): OFF — same
        //    idle win;
        //  - .downloading / .seeding (isActive — seeding INCLUDED): ON;
        //  - .queued (queue-eligible; libtorrent may promote it with no
        //    user action): ON — OFF here would starve the promotion chain;
        //  - nil state (fresh row, not yet observed): ON — unknown is never
        //    idle.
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
        // Positive control tying the ON cases to the house predicate:
        // every isActive state (minus paused/queued, handled above) keeps
        // the gate ON — the gate and isActive cannot drift on those.
        for state in [TorrentState.checking, .checkingResumeData,
                      .fetchingMetadata, .allocating, .moving] {
            torrent?.setStatus(makeFakeStatus(name: "n", state: state))
            await vm.refreshStatuses()
            XCTAssertTrue(vm.pollNeedsToRun,
                          "the active state \(state) must keep the gate ON")
            XCTAssertTrue(state.isActive,
                          "precondition: \(state) is isActive")
        }
        // Global-state discipline: a filter hiding the active row must NOT
        // switch the gate off (rows, never visibleRows).
        torrent?.setStatus(makeFakeStatus(name: "n", state: .downloading))
        await vm.refreshStatuses()
        vm.setNameFilter("no-such-name-matches-this")
        XCTAssertTrue(vm.visibleRows.isEmpty, "precondition: the filter hides everything")
        XCTAssertTrue(vm.pollNeedsToRun,
                      "the gate reads rows (FULL library), never visibleRows")

        // .stopped is DEFINITIVELY idle too (no engine presence — a
        // static row until the user Starts it). Observed LAST on purpose:
        // a .stopped row is immutable to status updates (refreshStatuses'
        // stopped guard (a) — in the real world a stopped row is never in
        // the engine snapshot, so no phase-1 status ever addresses it;
        // the fake here keeps the torrent in the session, which is why
        // this must be the final observation). The REAL stopped shape —
        // made by stop(), gone from the engine, surviving refresh passes
        // — is the dedicated testPollGateStoppedRowHoldsGateOff /
        // stopped-row refresh tests.
        torrent?.setStatus(makeFakeStatus(name: "n", state: .stopped))
        await vm.refreshStatuses()
        XCTAssertFalse(vm.pollNeedsToRun,
                       "all rows .stopped (2026-12-27 addition): gate OFF")
    }

    @MainActor
    func testPollGateStoppedRowHoldsGateOff() async throws {
        // The gate's stopped leg END TO END through the real stop() path
        // (the only way a row becomes .stopped): an observed-downloading
        // row is stopped (blob saved, torrent removed from the engine), the
        // gate switches OFF (no engine presence to poll), and a refresh
        // pass neither drops the row nor re-arms the gate (the stopped
        // guards — guard (b): the row was stopped at pass start and is
        // absent from the snapshot; the drop is skipped).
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

        // Refresh passes keep the row (guard (b)) and leave the gate OFF.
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
        // The gate's arm/disarm through the PUBLIC surface — the gate's
        // DECISION (isPolling), never timer timing.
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

        // Remove the last row: the gate settles OFF even with no refresh.
        torrent?.setStatus(makeFakeStatus(name: "n", state: .paused))
        await vm.refreshStatuses()
        XCTAssertFalse(vm.isPolling, "precondition: idle again")
        try await vm.remove(id: id, deleteFiles: false)
        XCTAssertFalse(vm.isPolling, "remove re-evaluates the gate (empty: OFF)")
        vm.stopPolling() // teardown hygiene (idempotent)
    }

    func testAlertDrainIntervalIs200Milliseconds() {
        // Reading the static never instantiates the engine or touches the
        // bridge — no session, no libtorrent.
        XCTAssertEqual(LibTorrentEngine.alertTimerInterval, 0.2,
                       "the alert-drain timer must run at 200 ms — the "
                       + "requirement's new cadence (was 100 ms)")
    }
}

/// A mutable, lock-guarded URL box for the provider-not-cached test: the
/// test flips the value between adds while the @MainActor provider closure
/// reads it at add time (same pattern as SelfTest.SyncFlag).
final class SavePathBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: URL

    init(_ url: URL) { stored = url }

    var value: URL {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}