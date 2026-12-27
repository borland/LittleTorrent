import Combine
import XCTest
@testable import LittleTorrent

// XCTest migration task, 2026-12-24: the view model's PURE logic — the
// unknown-id guards, the D1 stop ordering, row bookkeeping, and the refresh
// pass's membership/status-throw behavior — driven against the in-memory
// FakeEngine (no libtorrent, no bridge, no window).
//
// 2026-12-26 selftest trim: the `viewmodel` and `uistate` selftest scenarios
// were retired — their check inventory is covered here (add-failure-no-row,
// refresh row bookkeeping, remove, magnet-row, the enablement/label
// presentation side in RowPresentationTests, unknown-id guards) or by the
// retained real-engine scenarios (`alerts` proves the real alert loop
// delivers events on the main actor; `library`/`scriptingeA` prove the
// real stop/start state transitions). The two legs that were NOT yet unit
// form moved here: the event wake-up (attach()'s handler triggers a refresh
// — FakeEngine.deliverEvent stands in for the real delivery) and the
// polling timer (startPolling()'s ~1 s timer fires refreshStatuses on its
// own).
//
// The D1 ordering test (setAutoManage(false) THEN pause) is the unit form of
// 3c-M5's lesson: a bare pause reads .queued and the auto-manager un-pauses
// it — the ORDER is load-bearing and now proven without an engine.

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
            // The guard carries the id it was addressed with — the executor/
            // AE layers surface exactly this (B1).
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

    // MARK: D1 stop ordering / start resume

    func testStopOrdersSetAutoManageBeforePause() async throws {
        // D1 (2i/3c): stop(id) = setAutoManage(false) THEN pause() — in that
        // order. A bare pause leaves auto_managed set, the torrent reads
        // .queued, and the auto-manager is entitled to un-pause it (3c-M5).
        // The recorded call log is the proof; the order is the assertion.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        try await vm.stop(id: id)
        XCTAssertEqual(torrent.recordedCalls, ["setAutoManage(false)", "pause"])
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
        // (3b — presentation is derived elsewhere).
        XCTAssertEqual(rows.first?.name, "")
        XCTAssertNil(rows.first?.state)
        XCTAssertEqual(rows.first?.progress, 0.0)
        // The data reached the engine untouched (the view model neither
        // wraps nor re-encodes it).
        XCTAssertEqual(engine.addedData, [bytes])
    }

    func testAddFailureCreatesNoRow() async {
        // Guards the vacuity where a row is created BEFORE the add succeeds
        // (the retired `viewmodel` scenario's check 1, in unit form).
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
        // D3's unit form: the row exists immediately with an EMPTY name
        // (metadata not fetched); the name arrives at a refresh once the
        // status carries it — no network, no engine behavior assumed.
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
        // The remove fails -> the error propagates and the row is KEPT (the
        // list still reflects the session).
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
        // Column-headers requirement: the refresh pass carries the
        // rate/peer facts from TorrentStatus onto the row — the same pass
        // that carries name/progress/state (no separate polling path).
        // Distinct non-zero values per field: a swapped mapping (e.g.
        // downloadRate <-> uploadRate, peerCount <-> seedCount) fails the
        // assertions by value.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        // A fresh row (before any refresh) carries the honest-zero
        // defaults — the "not polled yet" side of the documented rule.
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
        // The documented removal-racing-a-refresh behavior (TorrentListViewModel
        // header): a status() throw on a torrent STILL IN the session snapshot
        // leaves the row UNCHANGED — this is exactly the transient
        // re-appearance the AE-path scenarios' bounded polls tolerate (the
        // remove-vs-refresh race). A later pass, once the torrent is gone
        // from the session, drops it.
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

    // MARK: Pause (improvement 2)

    func testPauseCallsBarePauseWithoutSetAutoManage() async throws {
        // The soft/hard distinction: pause(id) = the BARE engine pause(),
        // with NO setAutoManage preamble (contrast stop(id), whose recorded
        // log is ["setAutoManage(false)", "pause"]). A mutation that made
        // pause clear auto-manage first fails this test by name.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        try await vm.pause(id: id)
        XCTAssertEqual(torrent.recordedCalls, ["pause"])
    }

    func testPauseUnknownIDThrows() async {
        // Same unknown-id contract as start/stop (B1: the error carries the
        // id it was addressed with).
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

    // MARK: Stop-on-paused (improvements.md bug fix, 2026-12-26)

    func testStopEnabledAndWorkingOnJustPausedQueuedRow() async throws {
        // The bug's scenario end to end at the view-model layer: an
        // ACTIVE torrent is bare-paused; libtorrent then reports it
        // `.queued` (paused && autoManaged — the vendored current_stats_state
        // fact, LibTorrentTorrent.mapStatus). The pre-fix enablement rule
        // (stopEnabled == isActive) read that as "nothing to stop" and
        // DISABLED Stop; the fix keys Stop off "not hard-stopped" instead.
        // This test pins both halves: the row's stopEnabled is TRUE on the
        // .queued state, and stop(id:) still applies the D1 ordering to it
        // (setAutoManage(false) THEN pause — the hard stop makes the bare
        // pause stick).
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        let id = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123")
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }
        // Active, then bare-paused; the engine now reports .queued — the
        // just-paused state libtorrent actually produces.
        torrent.setStatus(makeFakeStatus(name: "test1", progress: 0.5,
                                         state: .downloading))
        try await vm.pause(id: id)
        torrent.setStatus(makeFakeStatus(name: "test1", progress: 0.5,
                                         state: .queued))
        await vm.refreshStatuses()
        let rows = await vm.rows
        XCTAssertEqual(rows.first?.state, .queued,
                       "the just-paused torrent must read .queued")
        XCTAssertTrue(rows.first?.stopEnabled == true,
                      "Stop MUST be enabled on a just-paused (.queued) row — "
                      + "the pre-fix isActive rule disabled it (the bug)")
        XCTAssertTrue(rows.first?.startEnabled == true)
        XCTAssertFalse(rows.first?.pauseEnabled == true,
                       "a queued torrent has nothing to pause")
        // And the Stop the user can now click WORKS on it: the D1 ordering,
        // no Start-first required.
        try await vm.stop(id: id)
        XCTAssertEqual(torrent.recordedCalls, ["pause", "setAutoManage(false)", "pause"])
    }

    // MARK: Bulk actions (improvement 2)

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

    func testBulkStopOrdersSetAutoManageBeforePausePerTorrent() async throws {
        // The D1 ordering holds for EVERY torrent of a bulk stop — not just
        // the first.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        var ids: [TorrentID] = []
        for _ in 0..<2 {
            ids.append(try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123"))
        }
        try await vm.stop(ids: ids)
        for id in ids {
            XCTAssertEqual(
                engine.fakeTorrent(id)?.recordedCalls,
                ["setAutoManage(false)", "pause"],
                "bulk stop must apply the D1 ordering to torrent \(id)")
        }
    }

    func testBulkPauseAppliesBarePauseToEveryID() async throws {
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        var ids: [TorrentID] = []
        for _ in 0..<2 {
            ids.append(try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123"))
        }
        try await vm.pause(ids: ids)
        for id in ids {
            XCTAssertEqual(engine.fakeTorrent(id)?.recordedCalls, ["pause"],
                           "bulk pause must bare-pause torrent \(id) " +
                           "with NO setAutoManage")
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

    // MARK: Selection state (improvement 2)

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
        // A torrent that vanishes from the session at a refresh pass drops
        // its row (existing behavior) AND its selection entry (new).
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

    // MARK: Save-path provider (piece 5b, resolution 3)

    func testConvenienceInitUsesConstantProvider() async throws {
        // F2's convenience path: init(engine:savePath:) maps to a CONSTANT
        // provider — every pre-5b call site keeps its exact behavior.
        let engine = FakeEngine()
        let vm = await makeViewModel(engine: engine)
        _ = try await vm.add(torrentData: Data("bytes".utf8))
        XCTAssertEqual(engine.addedSavePaths, [savePath],
                       "the convenience init must pass its savePath at add time")
    }

    func testAddRecordsProviderSavePathAtAddTime() async throws {
        // The provider is evaluated INSIDE add at add time and the value
        // reaches the engine as TorrentAddOptions.savePath (FakeEngine's
        // one recorded field — F8).
        let engine = FakeEngine()
        let dirA = URL(fileURLWithPath: "/tmp/lt-xctest-savepath-a")
        let vm = await TorrentListViewModel(engine: engine, savePathProvider: { dirA })
        _ = try await vm.add(torrentData: Data("bytes".utf8))
        XCTAssertEqual(engine.addedSavePaths, [dirA])
    }

    func testProviderEvaluatedAtAddTimeNeverCached() async throws {
        // 5b mutation M1's unit form: a provider cached at init would record
        // [dirA, dirA]; the live provider records [dirA, dirB]. The backing
        // value is mutated BETWEEN the adds — the proof is the second add's
        // recorded path.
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
        // 5b mutation M2's unit form: an explicit `savePath:` argument beats
        // the provider on BOTH add paths — the provider's dirA must never be
        // recorded while an override is given.
        let engine = FakeEngine()
        let dirA = URL(fileURLWithPath: "/tmp/lt-xctest-provider-a")
        let dirC = URL(fileURLWithPath: "/tmp/lt-xctest-override-c")
        let vm = await TorrentListViewModel(engine: engine, savePathProvider: { dirA })
        _ = try await vm.add(torrentData: Data("bytes".utf8), savePath: dirC)
        _ = try await vm.addMagnet(link: "magnet:?xt=urn:btih:abc123", savePath: dirC)
        XCTAssertEqual(engine.addedSavePaths, [dirC, dirC],
                       "an explicit savePath: must win over the provider")
    }

    // MARK: Row save-path wiring (Open Containing Folder, 2026-12-27)

    func testAddSeedsRowSavePathOnBothAddPaths() async throws {
        // Every appended row carries the save path it was added with —
        // the provider's value on `add`, the explicit override on
        // `addMagnet` (the same TorrentAddOptions.savePath the engine
        // received; "Open Containing Folder" addresses rows off this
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
        // The 1 s refresh pass re-reads the row's save path from the
        // frozen TorrentStatus.savePath — the engine stays the source of
        // truth (the append-time seed is corrected if the engine ever
        // reports a different directory). The phase-1 row construction
        // carries the field; a wiring-blind refresh would leave the stale
        // seed and fail here.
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

    // MARK: Event wake-up + polling timer (2026-12-26 selftest trim)

    @MainActor
    func testEngineEventWakeUpRefreshesRowWithoutManualRefresh() async throws {
        // The retired `viewmodel` scenario's event-wakeup check, in unit
        // form: the handler attach() registers must TRIGGER a refresh pass
        // when the engine delivers an event — no refreshStatuses() call
        // anywhere in this test. FakeEngine.deliverEvent stands in for the
        // real alert loop's main-actor delivery (the protocol's threading
        // contract); the REAL delivery side (libtorrent's 200 ms alert
        // loop posting torrentAdded and hopping to @MainActor) stays in the
        // `alerts` selftest scenario.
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

    // MARK: - Refresh/add race (2026-12-27 intermittent "vanished magnet" bug)
    //
    // The user-visible bug: opening a magnet flashed a row into the list,
    // the row vanished PERMANENTLY (self-healing refreshes did not restore
    // it), yet the torrent downloaded in the background and reappeared after
    // quit+restart. Mechanism: refreshStatuses() rebuilt `rows` wholesale
    // from its own pass-start captures and assigned last — a row appended by
    // a concurrent add WHILE the pass was suspended at an engine await was
    // silently squashed by that assignment, and because later passes only
    // ever iterate `rows`, the loss was permanent until relaunch (library
    // restore re-added it). The three tests below pin the race deterministically
    // with the SuspensionGate seams (FakeEngine.swift); each FAILS against the
    // pre-fix wholesale-assignment code and passes against the merge fix.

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
        // Interleaving A: the add lands while the pass is suspended inside a
        // status() call. Pre-fix, the pass iterated its pass-start row
        // capture and `rows = updated` squashed the freshly appended row —
        // the user's "flash then disappear", permanently.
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
        // The add lands MID-PASS: the row appears (the user's "flash")...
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
        // Interleaving B: the add lands while the pass is suspended INSIDE
        // torrents() — the snapshot was already taken (predating the add)
        // and the pass resumes holding it. Pre-fix, the membership check
        // dropped the new row ("not in the session snapshot") and the
        // wholesale assignment made the drop permanent. The pass-start row
        // capture must precede the snapshot await so a row added after the
        // snapshot is never judged by that snapshot's silence.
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
        // pass's (stale) snapshot, so the pre-fix final assignment
        // re-inserted its row — a zombie until the next pass dropped it.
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

    @MainActor
    func testPollingTimerFiresRefreshWithoutManualCall() async throws {
        // The retired `uistate` scenario's polling-smoke check, in STRONGER
        // unit form: that check was crash-safety only ("timer timing is
        // deliberately NOT asserted"); this one asserts the ~1 s timer
        // actually fires a refresh pass — startPolling() and then NO manual
        // refresh call anywhere. stopPolling() after a live timer covers
        // the smoke's teardown-crash half.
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

    // MARK: - Idle-CPU gating (2026-12-27 requirement)
    //
    // Three pins for the view model's half of the idle-CPU work:
    //  1. the refresh merge's EQUALITY GATE — an unchanged pass must emit
    //     NO objectWillChange (the pre-gate code assigned `rows = merged`
    //     unconditionally, churning every observing view once per tick);
    //  2. the poll-gate PREDICATE — the exact row-state truth table
    //     (empty off; all-hard-stopped off; active/queued/unknown on);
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
        // `rows = merged` (the pre-change code) fails the middle assertion
        // by name.
        let engine = FakeEngine()
        let vm = TorrentListViewModel(engine: engine, savePath: savePath)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        var emissions = 0
        let cancellable = vm.objectWillChange.sink { emissions += 1 }
        defer { cancellable.cancel() }

        // 1. Changed pass: the fresh (nil-state) row gains facts.
        engine.fakeTorrent(id)?.setStatus(
            makeFakeStatus(name: "n", progress: 0.5, state: .downloading))
        await vm.refreshStatuses()
        XCTAssertGreaterThan(emissions, 0,
                             "a refresh that changed the rows must emit")

        // 2. IDENTICAL pass: the merge produces the same rows — the gate
        //    must skip the assignment entirely (zero emissions, rows AND
        //    selection).
        emissions = 0
        await vm.refreshStatuses()
        XCTAssertEqual(emissions, 0,
                       "an unchanged refresh must NOT emit objectWillChange — "
                       + "the equality gate (merged != rows)")

        // 3. Changed again: emits (the gate gates, it does not disable).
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
        // The gate's truth table over the row-state facts — the resolved
        // design (TorrentListViewModel.pollNeedsToRun's doc):
        //  - empty library: OFF;
        //  - every row .paused (the hard-stop shape — paused AND not
        //    auto-managed, which libtorrent's queue manager never starts):
        //    OFF — the idle win;
        //  - .downloading / .seeding (isActive — seeding INCLUDED, the
        //    requirement's "active torrent"): ON;
        //  - .queued (queue-eligible; a soft pause reads it; libtorrent may
        //    promote it with no user action): ON — OFF here would starve
        //    the promotion chain;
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
                               "all rows .paused (hard-stopped): gate OFF")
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
                       "the last hard-stopped row observed: the timer cancels itself")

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
        // The engine-side cadence pin (2026-12-27 idle-CPU requirement:
        // 100 ms -> 200 ms). Reading the static never instantiates the
        // engine or touches the bridge — no session, no libtorrent.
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