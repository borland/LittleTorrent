import XCTest
@testable import LittleTorrent

// XCTest migration task, 2026-12-24: the view model's PURE logic — the
// unknown-id guards, the D1 stop ordering, row bookkeeping, and the refresh
// pass's membership/status-throw behavior — driven against the in-memory
// FakeEngine (no libtorrent, no bridge, no window). The integration-style
// checks that drive the REAL LibTorrentEngine through the same methods stay
// in the LT_SELFTEST `viewmodel`/`uistate` scenarios; this file pins the
// logic those scenarios exercise, deterministically and without a session.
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
        // (the viewmodel scenario's check 1, in unit form).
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
        // re-appearance the scripting scenario's bounded polls now tolerate
        // (the remove-vs-refresh race). A later pass, once the torrent is gone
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