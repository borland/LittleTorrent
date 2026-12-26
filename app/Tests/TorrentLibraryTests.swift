import XCTest
@testable import LittleTorrent

// Quit/restart persistence requirement (improvements.md 2026-12-26): the
// unit-test surface for the persisted torrent library.
//
// Durability discipline (decisions.md, piece 5a's empirical finding): the
// honest check is a CROSS-INSTANCE one — a second store over the same
// directory/suite observes what the first wrote. Every round-trip test here
// loads through a SECOND TorrentLibraryStore instance, never the one that
// saved, and never races a file-mtime/on-disk-plist window (a plain file
// write has completed when the call returns — that is precisely why the
// library is a file store and not UserDefaults).
//
// Coverage:
//  - store round-trips (records, sources, blobs), corruption degradation,
//    upsert/remove semantics, atomic-replace overwrite;
//  - the view model's library hooks: add/addMagnet write records, remove
//    drops record+blob, start/stop/pause mirror the state flags, and a nil
//    store is a total no-op;
//  - restoreLibrary: re-add with the persisted paused flag + resume blob,
//    the hard-stop re-application (setAutoManage(false)), the running
//    enforcement (resume()), and the blob-less fallback when the blob-carrying
//    add fails;
//  - persistTorrentStates: the state snapshot from live status, the blob
//    saves requested for every torrent, and the on-disk result read back
//    through a second store instance;
//  - AppSessionHolder.persistForTermination (in AppSessionHolderTests):
//    the quit-path payload — library written + session state saved.

final class TorrentLibraryStoreTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-library-\(UUID().uuidString)",
                                   isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func record(id: TorrentID = "abc123",
                        source: TorrentSource = .torrentFile(Data([1, 2, 3])),
                        savePath: URL = URL(fileURLWithPath: "/tmp/saves"),
                        name: String = "demo",
                        paused: Bool = false,
                        autoManaged: Bool = true) -> TorrentLibraryRecord {
        TorrentLibraryRecord(id: id, source: source, savePath: savePath,
                             name: name, paused: paused, autoManaged: autoManaged)
    }

    // MARK: Round-trips (cross-instance)

    func testSaveThenLoadThroughASecondStoreInstanceRoundTripsEveryField() throws {
        let writer = TorrentLibraryStore(directory: dir)
        let original = [
            record(id: "first", name: "alpha"),
            record(id: "second",
                   source: .magnet("magnet:?xt=urn:btih:ABC&dn=x"),
                   savePath: URL(fileURLWithPath: "/tmp/other"),
                   name: "beta", paused: true, autoManaged: false),
        ]
        XCTAssertTrue(writer.save(original), "the write itself must succeed")

        // The CROSS-INSTANCE read: a fresh store over the same directory.
        let reader = TorrentLibraryStore(directory: dir)
        let loaded = reader.load()
        XCTAssertEqual(loaded, original,
                       "every field (id, source bytes/link, savePath, name, "
                       + "paused, autoManaged) and the add order must survive "
                       + "the round-trip through a second store instance")
    }

    func testLoadWithNoFileIsEmpty() {
        let store = TorrentLibraryStore(directory: dir)
        XCTAssertEqual(store.load().count, 0,
                       "a first launch (no library.json) loads the empty list")
    }

    func testLoadWithCorruptFileIsEmptyAndDoesNotCrash() throws {
        try Data("this is not json at all {{{".utf8).write(
            to: dir.appendingPathComponent(TorrentLibraryStore.libraryFileName))
        let store = TorrentLibraryStore(directory: dir)
        XCTAssertEqual(store.load().count, 0,
                       "a corrupt library degrades to the empty list — the "
                       + "app starts clean rather than gating on a bad file")
    }

    func testSaveOverwritesThePreviousLibraryAtomically() throws {
        let store = TorrentLibraryStore(directory: dir)
        XCTAssertTrue(store.save([record(id: "one")]))
        XCTAssertTrue(store.save([record(id: "two"), record(id: "three")]))
        let reader = TorrentLibraryStore(directory: dir)
        XCTAssertEqual(reader.load().map(\.id), ["two", "three"],
                       "the second save REPLACES the library (no merge, no "
                       + "dupes) — the cross-instance read sees the new content")
    }

    func testUpsertReplacesByIdPreservingOrder() {
        let store = TorrentLibraryStore(directory: dir)
        store.save([record(id: "one", name: "old"), record(id: "two")])
        store.upsert(record(id: "one", name: "new"))
        store.upsert(record(id: "three"))
        let reader = TorrentLibraryStore(directory: dir)
        XCTAssertEqual(reader.load().map(\.id), ["one", "two", "three"],
                       "an upsert of an existing id replaces in place (order "
                       + "preserved); a new id appends")
        XCTAssertEqual(reader.load().first?.name, "new")
    }

    func testRemoveDropsOnlyTheTargetRecordAndItsBlob() throws {
        let store = TorrentLibraryStore(directory: dir)
        store.save([record(id: "keep"), record(id: "drop")])
        // Seed both blobs so the deletion is observable.
        try Data("blob-keep".utf8).write(to: store.resumeBlobURL(id: "keep"))
        try Data("blob-drop".utf8).write(to: store.resumeBlobURL(id: "drop"))

        store.remove(id: "drop")

        let reader = TorrentLibraryStore(directory: dir)
        XCTAssertEqual(reader.load().map(\.id), ["keep"],
                       "remove drops exactly the target record")
        XCTAssertNil(reader.readResumeBlob(id: "drop"),
                     "remove deletes the target's resume blob — the list is "
                     + "the authority; a removed torrent must not come back")
        XCTAssertEqual(reader.readResumeBlob(id: "keep"), Data("blob-keep".utf8),
                       "the surviving torrent's blob is untouched")
    }

    func testResumeBlobRoundTripAndAbsentBlob() throws {
        let store = TorrentLibraryStore(directory: dir)
        XCTAssertNil(store.readResumeBlob(id: "fresh"),
                     "a torrent with no persisted blob reads as nil")
        let blob = Data("fastresume-blob".utf8)
        try blob.write(to: store.resumeBlobURL(id: "ABCdef"))
        // The blob file name restates the engine's layout convention
        // (<lowercase-id>.resume) — pin it explicitly.
        XCTAssertEqual(store.resumeBlobURL(id: "ABCdef").lastPathComponent,
                       "abcdef.resume")
        XCTAssertEqual(store.readResumeBlob(id: "abcdef"), blob,
                       "the blob written under the engine's name reads back")
        store.deleteResumeBlob(id: "abcdef")
        XCTAssertNil(store.readResumeBlob(id: "abcdef"))
        store.deleteResumeBlob(id: "never-existed") // best-effort: no throw
    }
}

final class TorrentListViewModelLibraryTests: XCTestCase {

    private var dir: URL!
    private var store: TorrentLibraryStore!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-vmlibrary-\(UUID().uuidString)",
                                   isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = TorrentLibraryStore(directory: dir)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func viewModel(engine: FakeEngine) async -> TorrentListViewModel {
        let saveDir: URL = dir // captured by value — no self-capture in the closure
        return await TorrentListViewModel(
            engine: engine, savePathProvider: { saveDir }, libraryStore: store)
    }

    // MARK: Mutation hooks

    func testAddWritesARecordWithTheFileSourceAndSavePath() async throws {
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let data = Data("torrent-bytes".utf8)
        let id = try await vm.add(torrentData: data, savePath: dir)

        let reader = TorrentLibraryStore(directory: dir) // cross-instance
        let loaded = reader.load()
        XCTAssertEqual(loaded.count, 1)
        let record = try XCTUnwrap(loaded.first)
        XCTAssertEqual(record.id, id)
        XCTAssertEqual(record.source, .torrentFile(data),
                       "the record must carry the EXACT file bytes — the "
                       + "durable re-add input")
        XCTAssertEqual(record.savePath, dir)
        XCTAssertEqual(record.paused, false)
        XCTAssertEqual(record.autoManaged, true,
                       "a fresh add carries the engine defaults")
    }

    func testAddMagnetWritesAMagnetSourceRecord() async throws {
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let link = "magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84&dn=alpine"
        let id = try await vm.addMagnet(link: link, savePath: dir)

        let reader = TorrentLibraryStore(directory: dir)
        let record = try XCTUnwrap(reader.load().first)
        XCTAssertEqual(record.id, id)
        XCTAssertEqual(record.source, .magnet(link),
                       "the magnet link as given is the durable re-add input")
    }

    func testFailedAddWritesNoRecord() async throws {
        let engine = FakeEngine()
        engine.setAddError(FakeEngineError.addRejected)
        let vm = await viewModel(engine: engine)
        do {
            _ = try await vm.add(torrentData: Data("x".utf8))
            XCTFail("the add must throw")
        } catch {}
        let reader = TorrentLibraryStore(directory: dir)
        XCTAssertEqual(reader.load().count, 0,
                       "a failed add persists nothing — same rule as the row")
    }

    func testRemoveDeletesTheRecordAndBlob() async throws {
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("x".utf8))
        try Data("blob".utf8).write(to: store.resumeBlobURL(id: id))

        try await vm.remove(id: id, deleteFiles: false)

        let reader = TorrentLibraryStore(directory: dir)
        XCTAssertEqual(reader.load().count, 0,
                       "remove drops the persisted record")
        XCTAssertNil(reader.readResumeBlob(id: id),
                     "remove drops the persisted blob too")
    }

    func testStartStopPauseMirrorTheStateFlags() async throws {
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("x".utf8))

        try await vm.stop(id: id)
        var record = try XCTUnwrap(
            TorrentLibraryStore(directory: dir).load().first)
        XCTAssertEqual(record.paused, true, "Stop pauses")
        XCTAssertEqual(record.autoManaged, false,
                       "Stop takes the torrent out of the queue manager's hands")

        try await vm.start(id: id)
        record = try XCTUnwrap(
            TorrentLibraryStore(directory: dir).load().first)
        XCTAssertEqual(record.paused, false, "Start resumes")
        XCTAssertEqual(record.autoManaged, false,
                       "Start does not re-enable auto-manage (resume() only "
                       + "clears the paused flag — the record must not invent "
                       + "a flag the engine never set)")

        try await vm.pause(id: id)
        record = try XCTUnwrap(
            TorrentLibraryStore(directory: dir).load().first)
        XCTAssertEqual(record.paused, true, "Pause pauses")
        XCTAssertEqual(record.autoManaged, false,
                       "a bare Pause does not touch autoManaged (2i/3c soft "
                       + "pause semantics)")
    }

    func testNilLibraryStoreIsATotalNoOp() async throws {
        // Every pre-feature call site keeps compiling and behaving: with no
        // store, add/remove/start/stop/pause run and persist nothing.
        let engine = FakeEngine()
        let vm = await TorrentListViewModel(engine: engine, savePath: dir)
        let id = try await vm.add(torrentData: Data("x".utf8))
        try await vm.stop(id: id)
        try await vm.remove(id: id, deleteFiles: false)
        XCTAssertEqual(store.load().count, 0,
                       "a nil store writes nothing anywhere")
        let restored = await vm.restoreLibrary()
        XCTAssertEqual(restored, 0)
        let persisted = await vm.persistTorrentStates()
        XCTAssertEqual(persisted.count, 0)
    }

    // MARK: Restore

    func testRestoreReAddsFromTheRecordWithPausedFlagAndBlob() async throws {
        let engine = FakeEngine()
        let blob = Data("fastresume".utf8)
        try blob.write(to: store.resumeBlobURL(id: "id-1"))
        store.save([TorrentLibraryRecord(
            id: "id-1", source: .torrentFile(Data("bytes".utf8)),
            savePath: dir, name: "demo", paused: true, autoManaged: false)])

        let vm = await viewModel(engine: engine)
        let restored = await vm.restoreLibrary()

        XCTAssertEqual(restored, 1)
        let rows = await vm.rows
        XCTAssertEqual(rows.count, 1, "the restored torrent has a row")
        // The FakeEngine mints its own ids; the ADD itself is what is under
        // test — the options must carry the persisted state.
        XCTAssertEqual(engine.addedPaused, [true],
                       "the persisted paused flag reaches the add options")
        XCTAssertEqual(engine.addedResumeData.map { $0 == blob }, [true],
                       "the engine's persisted blob reaches the add options "
                       + "as resumeData")
        XCTAssertEqual(engine.addedData, [Data("bytes".utf8)])
        // A hard-stopped record re-applies autoManage(false); paused records
        // do NOT get resume() (that would undo the pause).
        let torrent = try XCTUnwrap(engine.fakeTorrent(rows.first?.id ?? ""))
        XCTAssertEqual(torrent.recordedCalls, ["setAutoManage(false)"],
                       "the hard-stop intent is re-applied; a paused torrent "
                       + "must NOT be resumed")
    }

    func testRestoreOfARunningTorrentEnforcesRunningViaResume() async throws {
        let engine = FakeEngine()
        store.save([TorrentLibraryRecord(
            id: "id-1", source: .magnet("magnet:?xt=urn:btih:ABC"),
            savePath: dir, name: "", paused: false, autoManaged: true)])

        let vm = await viewModel(engine: engine)
        let restored = await vm.restoreLibrary()

        XCTAssertEqual(restored, 1)
        let rows = await vm.rows
        let torrent = try XCTUnwrap(engine.fakeTorrent(rows.first?.id ?? ""))
        XCTAssertEqual(torrent.recordedCalls, ["resume"],
                       "a record that says running is ENFORCED via resume() — "
                       + "a stale blob claiming paused must not override it "
                       + "(the bridge ORs the blob's paused flag and never "
                       + "clears it)")
        XCTAssertEqual(engine.addedLinks, ["magnet:?xt=urn:btih:ABC"])
    }

    func testRestoreFallsBackToABloblessAddWhenTheBlobAddFails() async throws {
        let engine = FakeEngine()
        engine.setFailAddsCarryingResumeData(true) // corrupt-blob simulation
        let blob = Data("corrupt".utf8)
        try blob.write(to: store.resumeBlobURL(id: "id-1"))
        store.save([TorrentLibraryRecord(
            id: "id-1", source: .torrentFile(Data("bytes".utf8)),
            savePath: dir, name: "demo", paused: false, autoManaged: true)])

        let vm = await viewModel(engine: engine)
        let restored = await vm.restoreLibrary()

        XCTAssertEqual(restored, 1,
                       "a stale/corrupt blob must not cost the user the "
                       + "torrent — the blob-less retry succeeds")
        // Two add attempts: the blob-carrying one (failed) and the fallback.
        XCTAssertEqual(engine.addedResumeData.count, 2)
        XCTAssertEqual(engine.addedResumeData[0], blob)
        XCTAssertNil(engine.addedResumeData[1],
                     "the retry carries NO resume data")
    }

    func testRestoreKeepsARecordThatFailsBothWays() async throws {
        let engine = FakeEngine()
        engine.setAddError(FakeEngineError.addRejected) // both attempts fail
        store.save([TorrentLibraryRecord(
            id: "id-1", source: .torrentFile(Data("bytes".utf8)),
            savePath: dir, name: "demo", paused: false, autoManaged: true)])

        let vm = await viewModel(engine: engine)
        let restored = await vm.restoreLibrary()

        XCTAssertEqual(restored, 0)
        let rows = await vm.rows
        XCTAssertEqual(rows.count, 0, "no row for a torrent that could not be added")
        let reader = TorrentLibraryStore(directory: dir)
        XCTAssertEqual(reader.load().count, 1,
                       "the record is KEPT — a silently dropped record would "
                       + "lose the torrent permanently")
    }

    // MARK: Quit-path snapshot

    func testPersistTorrentStatesSnapshotsStatesSavesBlobsAndWritesDisk() async throws {
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        let torrent = try XCTUnwrap(engine.fakeTorrent(id))
        // The live session says: named, paused (hard stop), not auto-managed.
        var status = makeFakeStatus(name: "snapshot-name", progress: 0.42)
        status.state = .paused
        status.autoManaged = false
        status.savePath = dir
        torrent.setStatus(status)
        torrent.setResumeBlob(Data("fresh-blob".utf8))

        let persisted = await vm.persistTorrentStates()

        XCTAssertEqual(persisted.count, 1)
        let record = try XCTUnwrap(persisted.first)
        XCTAssertEqual(record.name, "snapshot-name",
                       "the snapshot refreshes the name from live status")
        XCTAssertEqual(record.paused, true,
                       "paused is derived from the state (!isActive)")
        XCTAssertEqual(record.autoManaged, false)
        XCTAssertEqual(record.savePath, dir)
        XCTAssertEqual(record.source, .torrentFile(Data("bytes".utf8)),
                       "the add-time source survives the snapshot untouched")
        // The blob save was requested (the engine's alert loop is what
        // writes the file in production; the FakeEngine records the call).
        XCTAssertEqual(torrent.recordedCalls, ["saveResumeData"],
                       "the quit path must request a fresh resume blob for "
                       + "every torrent")
        // The on-disk truth, read through a SECOND store instance.
        let reader = TorrentLibraryStore(directory: dir)
        let loaded = reader.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.name, "snapshot-name")
        XCTAssertEqual(loaded.first?.paused, true)
        XCTAssertEqual(loaded.first?.autoManaged, false)
    }

    func testPersistTorrentStatesKeepsTheRecordWhenStatusThrows() async throws {
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        try XCTUnwrap(engine.fakeTorrent(id)).setStatusError(
            FakeEngineError.statusThrew)

        let persisted = await vm.persistTorrentStates()

        XCTAssertEqual(persisted.count, 1,
                       "a status hiccup must not drop the record")
        XCTAssertEqual(persisted.first?.name, "",
                       "the previous fields are kept (the add-time name)")
        XCTAssertEqual(persisted.first?.paused, false)
    }

    func testPersistTorrentStatesWithNoStoreReturnsEmptyAndWritesNothing() async throws {
        let engine = FakeEngine()
        let vm = await TorrentListViewModel(engine: engine, savePath: dir)
        _ = try await vm.add(torrentData: Data("x".utf8))
        let persisted = await vm.persistTorrentStates()
        XCTAssertEqual(persisted.count, 0)
        XCTAssertEqual(store.load().count, 0)
    }
}