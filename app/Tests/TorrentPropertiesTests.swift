import XCTest
@testable import LittleTorrent

// Properties requirement (improvements.md, 2026-12-26) XCTest surface: the
// sub-window's pure logic and its data model, driven against FakeEngine —
// no libtorrent, no bridge, no window (the D6/FakeEngine discipline).
//
// What is pinned HERE (the view wiring itself — the context-menu/toolbar
// Buttons, the openWindow call, the Canvas draw — is structural proof plus
// user-eyeball territory; the logic beneath it is all pinned here):
//
//  - PropertiesPresentation: the binary size ladder (clamp, TB cap, pinned
//    en_US_POSIX decimals) and the Size line's wanted-size parenthetical;
//  - PieceGridMetrics: the column clamp, the ceil row count, the content
//    height, and the index->rect mapping — the exact math the Canvas draw
//    and the tests share;
//  - PieceCellColor: the two-state collapse (the frozen surface's Bool
//    bitmap admits exactly two colors — the requirement's "other statuses"
//    never reach the app layer; the evidence is in the model's header);
//  - PropertiesEnablement: the requirement's "When one torrent is selected"
//    rule as a total function (0 / 1 / many);
//  - TorrentPropertiesModel.refresh()'s contract over FakeEngine: the
//    snapshot plumbing (status + files + pieces, with call counts), the
//    absent state for an unknown id, absence-is-not-terminal (self-heal),
//    transient status throws keeping the last observation, and per-query
//    failures publishing nil sections (the no-metadata shape);
//  - the AppSessionHolder engine seam the window's lookup closure rides
//    (nil before bootstrap / for unknown ids; the live handle after).
//
// The availability-grid DROP is a documented audit finding (libtorrent has
// piece_availability; the frozen surface does not) — there is nothing to
// test for data that is deliberately not on the surface; the finding lives
// in TorrentPropertiesModel.swift's header.

final class TorrentPropertiesTests: XCTestCase {

    // MARK: Pure presentation — sizes

    func testSizeTextBinaryLadderClampAndCap() {
        // Below 1 KB: whole bytes, no decimal.
        XCTAssertEqual(PropertiesPresentation.sizeText(0), "0 B")
        XCTAssertEqual(PropertiesPresentation.sizeText(1), "1 B")
        XCTAssertEqual(PropertiesPresentation.sizeText(999), "999 B")
        XCTAssertEqual(PropertiesPresentation.sizeText(1023), "1023 B")
        // At/above 1 KB: one decimal, en_US_POSIX-pinned ASCII point.
        XCTAssertEqual(PropertiesPresentation.sizeText(1024), "1.0 KB")
        XCTAssertEqual(PropertiesPresentation.sizeText(1536), "1.5 KB")
        XCTAssertEqual(PropertiesPresentation.sizeText(1024 * 1024), "1.0 MB")
        XCTAssertEqual(PropertiesPresentation.sizeText(1536 * 1024), "1.5 MB")
        XCTAssertEqual(
            PropertiesPresentation.sizeText(3 * 1024 * 1024 * 1024), "3.0 GB")
        // Negative clamps to 0 (defensive totality, the speedText rule).
        XCTAssertEqual(PropertiesPresentation.sizeText(-5), "0 B")
        // The ladder tops out at TB (like speedText): Int64.max is
        // 2^63-1 bytes = 2^23-ε TiB -> "8388608.0 TB", never a new unit.
        XCTAssertEqual(
            PropertiesPresentation.sizeText(Int64.max), "8388608.0 TB")
    }

    func testSizeLineAppendsWantedOnlyWhenSmaller() {
        // Equal total/wanted: no parenthetical (it would be noise).
        XCTAssertEqual(
            PropertiesPresentation.sizeLine(total: 2048, wanted: 2048),
            "2.0 KB")
        // Deselected files: the wanted size rides in parentheses.
        XCTAssertEqual(
            PropertiesPresentation.sizeLine(total: 2048, wanted: 1024),
            "2.0 KB (1.0 KB wanted)")
    }

    // MARK: Pure presentation — grid layout math

    func testGridColumnCountClampsAtOne() {
        // Degenerate widths still yield a valid 1-column grid (no zero
        // divisor downstream — rowCount/cellRect assume columns > 0).
        XCTAssertEqual(PieceGridMetrics.columns(forWidth: 0), 1)
        XCTAssertEqual(PieceGridMetrics.columns(forWidth: -10), 1)
        XCTAssertEqual(PieceGridMetrics.columns(forWidth: 8.9), 1)
        // Exactly one cell+spacing fits.
        XCTAssertEqual(PieceGridMetrics.columns(forWidth: 9), 1)
        XCTAssertEqual(PieceGridMetrics.columns(forWidth: 17), 2)
        // 100 pt fits 11 columns (11*8 + 10*1 = 98 <= 100; 12 needs 107).
        XCTAssertEqual(PieceGridMetrics.columns(forWidth: 100), 11)
    }

    func testGridRowCountCeils() {
        XCTAssertEqual(PieceGridMetrics.rowCount(pieceCount: 0, columns: 5), 0)
        XCTAssertEqual(PieceGridMetrics.rowCount(pieceCount: 1, columns: 5), 1)
        XCTAssertEqual(PieceGridMetrics.rowCount(pieceCount: 5, columns: 5), 1)
        XCTAssertEqual(PieceGridMetrics.rowCount(pieceCount: 6, columns: 5), 2)
        XCTAssertEqual(PieceGridMetrics.rowCount(pieceCount: 10, columns: 3), 4)
        XCTAssertEqual(PieceGridMetrics.rowCount(pieceCount: 9, columns: 3), 3)
    }

    func testGridContentHeight() {
        // rows * cellSize + (rows - 1) * spacing — gaps BETWEEN rows only.
        XCTAssertEqual(PieceGridMetrics.contentHeight(rows: 0), 0)
        XCTAssertEqual(PieceGridMetrics.contentHeight(rows: 1), 8)
        XCTAssertEqual(PieceGridMetrics.contentHeight(rows: 2), 17)
        XCTAssertEqual(PieceGridMetrics.contentHeight(rows: 10), 89)
    }

    func testGridCellRectMapsIndexToRowColumn() {
        // Row-major: index = row * columns + column.
        XCTAssertEqual(
            PieceGridMetrics.cellRect(index: 0, columns: 3),
            CGRect(x: 0, y: 0, width: 8, height: 8))
        // index 2 in 3 columns -> row 0, column 2.
        XCTAssertEqual(
            PieceGridMetrics.cellRect(index: 2, columns: 3),
            CGRect(x: 18, y: 0, width: 8, height: 8))
        // index 4 in 3 columns -> row 1, column 1.
        XCTAssertEqual(
            PieceGridMetrics.cellRect(index: 4, columns: 3),
            CGRect(x: 9, y: 9, width: 8, height: 8))
    }

    // MARK: Pure presentation — color collapse & enablement

    func testPieceCellColorCollapse() {
        // The frozen surface's Bool bitmap admits exactly two colors:
        // present -> green(.downloaded), absent -> white(.notDownloaded).
        XCTAssertEqual(PieceCellColor.color(have: true), .downloaded)
        XCTAssertEqual(PieceCellColor.color(have: false), .notDownloaded)
    }

    func testEnablementExactlyOneRule() {
        let rowA = TorrentRow(id: "a", name: "", progress: 0.0, state: nil)
        let rowB = TorrentRow(id: "b", name: "", progress: 0.0, state: nil)
        // 0 targets (nothing selected) -> disabled.
        XCTAssertNil(PropertiesEnablement.targetID([]))
        // Exactly one -> its id (the requirement's "one torrent is
        // selected").
        XCTAssertEqual(PropertiesEnablement.targetID([rowA]), "a")
        // 2+ (a bulk selection) -> disabled (the window shows ONE torrent).
        XCTAssertNil(PropertiesEnablement.targetID([rowA, rowB]))
        XCTAssertNil(PropertiesEnablement.targetID([rowB, rowA, rowA]))
    }

    // MARK: Model over FakeEngine

    /// A model whose lookup resolves through FakeEngine's session map —
    /// the same shape the production closure rides (the holder's seam).
    /// async: the model's init is main-actor isolated, and the test body
    /// is a nonisolated XCTest context (the house pattern — TorrentList
    /// ViewModelTests' makeViewModel).
    private func makeModel(
        engine: FakeEngine, id: TorrentID
    ) async -> TorrentPropertiesModel {
        await TorrentPropertiesModel(torrentID: id) { tid in
            await engine.torrent(id: tid)
        }
    }

    /// Adds a magnet through FakeEngine and gives its torrent a named,
    /// downloading status — the shared fixture for the model tests.
    private func addFakeTorrent(
        to engine: FakeEngine, name: String = "test.iso"
    ) async throws -> (TorrentID, FakeTorrent) {
        let id = try await engine.addMagnet(
            link: "magnet:?xt=urn:btih:" + String(repeating: "0", count: 40),
            options: TorrentAddOptions(
                savePath: URL(fileURLWithPath: "/tmp")))
        let torrent = try XCTUnwrap(engine.fakeTorrent(id))
        torrent.setStatus(makeFakeStatus(
            name: name, progress: 0.5, state: .downloading))
        return (id, torrent)
    }

    func testRefreshPublishesSnapshotWithStatusFilesAndPieces() async throws {
        let engine = FakeEngine()
        let (id, torrent) = try await addFakeTorrent(to: engine)
        let files = [
            TorrentFile(index: 0, name: "a.iso", size: 2048, progress: 0.5),
            TorrentFile(index: 1, name: "dir/b.txt", size: 100, progress: 0.0),
        ]
        let pieces = TorrentPieceStatus(
            pieceCount: 4, pieceLength: 512,
            havePieces: [true, true, false, false])
        torrent.setFiles(files)
        torrent.setPieceStatus(pieces)

        let model = await makeModel(engine: engine, id: id)
        await model.refresh()

        // The published state is main-actor isolated; the nonisolated test
        // body reads it with await (the house pattern — `await vm.rows`).
        let state = await model.state
        guard case .available(let snapshot) = state else {
            XCTFail("a present torrent with a readable status must publish "
                + ".available, got \(state)")
            return
        }
        // The status snapshot rides through untouched ...
        XCTAssertEqual(snapshot.status.name, "test.iso")
        XCTAssertEqual(snapshot.status.state, .downloading)
        // ... and both per-torrent queries land in the snapshot.
        XCTAssertEqual(snapshot.files, files)
        XCTAssertEqual(snapshot.pieces, pieces)
        // The plumbing proof: each query was called exactly once this pass.
        XCTAssertEqual(torrent.filesCallCount, 1)
        XCTAssertEqual(torrent.pieceStatusCallCount, 1)
    }

    func testRefreshAbsentWhenTorrentUnknown() async {
        let engine = FakeEngine()
        let model = await makeModel(engine: engine, id: "no-such-id")
        await model.refresh()
        let state = await model.state
        guard case .absent = state else {
            XCTFail("an unknown id must publish .absent, got \(state)")
            return
        }
    }

    func testRefreshSelfHealsWhenTorrentReappears() async throws {
        let engine = FakeEngine()
        let (id, torrent) = try await addFakeTorrent(to: engine)
        // The session-presence toggle stands in for forget/re-add WITH THE
        // SAME id: FakeEngine's add path mints fresh ids ("fake-N"), so a
        // real re-add cannot reproduce the identity the model watches. The
        // property under test — absence is never terminal, every pass
        // re-evaluates the lookup — is exactly what the toggle exercises.
        let box = HandleBox()
        box.torrent = torrent
        let model = await TorrentPropertiesModel(torrentID: id) { _ in
            box.torrent
        }

        await model.refresh()
        var state = await model.state
        guard case .available = state else {
            XCTFail("precondition: the first pass must be .available")
            return
        }
        box.torrent = nil
        await model.refresh()
        state = await model.state
        guard case .absent = state else {
            XCTFail("a vanished torrent must publish .absent")
            return
        }
        box.torrent = torrent
        await model.refresh()
        state = await model.state
        guard case .available = state else {
            XCTFail("absence must NOT be terminal — a reappearing torrent "
                + "must heal back to .available")
            return
        }
    }

    func testStatusThrowKeepsLastObservation() async throws {
        let engine = FakeEngine()
        let (id, torrent) = try await addFakeTorrent(to: engine)
        let model = await makeModel(engine: engine, id: id)

        // A status throw BEFORE any observation keeps .loading — it must
        // not fabricate .absent (the torrent IS in the session; the throw
        // is transient or a removal racing the pass).
        torrent.setStatusError(FakeEngineError.statusThrew)
        await model.refresh()
        var state = await model.state
        guard case .loading = state else {
            XCTFail("a status throw on a present torrent must not publish "
                + ".absent, got \(state)")
            return
        }

        // A clean pass observes ...
        torrent.setStatusError(nil)
        torrent.setStatus(makeFakeStatus(name: "first", state: .downloading))
        await model.refresh()
        state = await model.state
        guard case .available(let observed) = state else {
            XCTFail("precondition: the clean pass must be .available")
            return
        }
        XCTAssertEqual(observed.status.name, "first")

        // ... and a LATER throw keeps that last observation untouched
        // (TorrentListViewModel.refreshStatuses' pattern, applied).
        torrent.setStatus(makeFakeStatus(name: "second", state: .seeding))
        torrent.setStatusError(FakeEngineError.statusThrew)
        await model.refresh()
        state = await model.state
        guard case .available(let kept) = state else {
            XCTFail("a transient status throw must keep .available")
            return
        }
        XCTAssertEqual(kept.status.name, "first",
                       "a transient status throw must keep the LAST "
                       + "observation, not re-read or wipe it")
    }

    func testFilesQueryFailurePublishesNilFiles() async throws {
        let engine = FakeEngine()
        let (id, torrent) = try await addFakeTorrent(to: engine)
        // The no-metadata shape: files() throws (the bridge returns nil),
        // pieceStatus() would too — but each fails INDEPENDENTLY, and the
        // status snapshot still publishes. Here: files fails, pieces OK.
        torrent.setFilesError(FakeEngineError.filesThrew)
        torrent.setPieceStatus(TorrentPieceStatus(
            pieceCount: 2, pieceLength: 1024, havePieces: [true, false]))

        let model = await makeModel(engine: engine, id: id)
        await model.refresh()
        let state = await model.state
        guard case .available(let snapshot) = state else {
            XCTFail("a files() failure must not sink the whole snapshot")
            return
        }
        XCTAssertNil(snapshot.files, "a failed files() query publishes nil "
            + "(\"unavailable\"), never an empty list (\"no files\")")
        XCTAssertEqual(snapshot.pieces?.pieceCount, 2)
        XCTAssertEqual(snapshot.status.name, "test.iso")
    }

    func testPieceStatusQueryFailurePublishesNilPieces() async throws {
        let engine = FakeEngine()
        let (id, torrent) = try await addFakeTorrent(to: engine)
        torrent.setPieceStatusError(FakeEngineError.pieceStatusThrew)
        torrent.setFiles([TorrentFile(
            index: 0, name: "a.iso", size: 10, progress: 0.0)])

        let model = await makeModel(engine: engine, id: id)
        await model.refresh()
        let state = await model.state
        guard case .available(let snapshot) = state else {
            XCTFail("a pieceStatus() failure must not sink the snapshot")
            return
        }
        XCTAssertNil(snapshot.pieces, "a failed pieceStatus() query "
            + "publishes nil, never an empty bitmap")
        XCTAssertEqual(snapshot.files?.count, 1)
        XCTAssertEqual(snapshot.status.name, "test.iso")
    }

    // MARK: The holder's engine seam (the window's lookup path)

    private var tempResumeDir: URL!

    override func setUpWithError() throws {
        tempResumeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "lt-xctest-properties-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempResumeDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempResumeDir)
    }

    func testTorrentSeamIsNilBeforeBootstrapAndForUnknownIDs() async throws {
        let engine = FakeEngine()
        let holder = await AppSessionHolder(
            environmentFactory: {
                try AppEnvironment(
                    resumeDirectory: self.tempResumeDir, engine: engine)
            },
            scriptingInstaller: { _ in })

        // Before bootstrap: no environment -> nil (the window's .absent
        // path — honest for a restored window on a cold launch, and
        // self-healing because the model keeps polling).
        let before = await holder.torrent(id: "anything")
        XCTAssertNil(before)

        // After bootstrap: the seam resolves a KNOWN id (precondition for
        // the unknown-id leg below — a seam that confuses ids must not
        // pass both legs at once).
        await holder.startBootstrapIfNeeded()
        let viewModel = try await MainActor.run {
            try XCTUnwrap(holder.viewModel)
        }
        let knownID = try await viewModel.add(torrentData: Data("x".utf8))
        let known = await holder.torrent(id: knownID)
        XCTAssertNotNil(known)

        // ... and an id the session does not know is nil — the seam must
        // resolve THE REQUESTED id, never "whatever the session happens
        // to hold" (an id-confusing seam fails this leg).
        let unknown = await holder.torrent(id: "no-such-id")
        XCTAssertNil(unknown)
    }

    func testTorrentSeamReturnsTheEngineHandleAfterBootstrap() async throws {
        let engine = FakeEngine()
        let holder = await AppSessionHolder(
            environmentFactory: {
                try AppEnvironment(
                    resumeDirectory: self.tempResumeDir, engine: engine)
            },
            scriptingInstaller: { _ in })
        await holder.startBootstrapIfNeeded()

        let viewModel = try await MainActor.run {
            try XCTUnwrap(holder.viewModel)
        }
        let id = try await viewModel.add(torrentData: Data("x".utf8))

        // The seam resolves the LIVE handle for a known id ...
        let resolved = await holder.torrent(id: id)
        XCTAssertEqual(resolved?.id, id)
        // ... and it IS the session's handle (identity, not a copy — the
        // window's queries must land on the same torrent object the list
        // acts on). `any Torrent` is not a class-constrained protocol, so
        // the identity check bridges through AnyObject.
        let direct = await engine.torrent(id: id)
        let resolvedObject = try XCTUnwrap(resolved) as AnyObject
        let directObject = try XCTUnwrap(direct) as AnyObject
        XCTAssertTrue(resolvedObject === directObject)
    }
}

// MARK: - Test helpers

/// A lock-guarded mutable torrent handle — the CompletionFlag pattern
/// (TorrentListViewModel.swift), used by the self-heal test to toggle
/// session presence for ONE identity (FakeEngine's add path mints fresh
/// ids, so it cannot reproduce a re-add under the same id).
private final class HandleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (any Torrent)?

    var torrent: (any Torrent)? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}