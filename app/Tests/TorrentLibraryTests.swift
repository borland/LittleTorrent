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
//    drops record+blob (including the stopped-row variant, which skips the
//    engine call), start/stop/pause mirror the state flags (re-pinned by
//    the 2026-12-27 pause/stop fix: stop mirrors `stopped`, pause mirrors
//    paused+autoManaged=false, start-on-stopped is the re-add path), and a
//    nil store is a total no-op;
//  - restoreLibrary: re-add with the persisted paused flag + resume blob,
//    the held (paused) re-application (setAutoManage(false)), the running
//    enforcement (resume()), the blob-less fallback when the blob-carrying
//    add fails, and the STOPPED record's restore-without-engine-add
//    (restart-stays-stopped);
//  - the schema evolution: a library.json written before the `stopped`
//    field existed decodes with stopped=false (the whole old library stays
//    decodable — load()'s corruption rule never fires);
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

    func testLibraryJSONWithoutTheStoppedKeyDecodesAsNotStopped() throws {
        // Schema evolution (the `stopped` field, 2026-12-27 pause/stop fix):
        // a library.json written BEFORE the field existed must still decode —
        // every record's `stopped` defaults to false (the honest decode: an
        // old library only ever held in-engine torrents). Without the
        // decode-defaulting custom Codable, the missing REQUIRED key would
        // make the WHOLE file undecodable and load()'s corruption rule would
        // drop the user's entire list.
        //
        // Built the honest way: save through the store (new format, key
        // present), then strip the key from the file with JSONSerialization
        // (format-agnostic — no hand-written JSON to drift from the encoder)
        // and read back through a SECOND store instance.
        let writer = TorrentLibraryStore(directory: dir)
        XCTAssertTrue(writer.save([
            record(id: "old-one", paused: true, autoManaged: false),
            record(id: "old-two"),
        ]))
        let fileURL = writer.libraryURL
        var json = try JSONSerialization.jsonObject(
            with: Data(contentsOf: fileURL), options: [])
        guard var array = json as? [[String: Any]] else {
            XCTFail("the library file must be a JSON array of records"); return
        }
        for index in array.indices {
            XCTAssertNotNil(array[index]["stopped"],
                            "precondition: the new format writes the key")
            array[index].removeValue(forKey: "stopped")
        }
        json = array
        let stripped = try JSONSerialization.data(
            withJSONObject: json, options: [])
        try stripped.write(to: fileURL)

        let reader = TorrentLibraryStore(directory: dir)
        let loaded = reader.load()
        XCTAssertEqual(loaded.count, 2,
                       "the old-format library must NOT degrade to empty — "
                       + "the decode-default keeps the whole list decodable")
        XCTAssertEqual(loaded.map(\.id), ["old-one", "old-two"])
        XCTAssertTrue(loaded.allSatisfy { !$0.stopped },
                      "a record without the key decodes stopped=false")
        // A decode-default regression degrades the list to empty (the M5
        // mutation proof showed exactly that). Stop HERE so the indexed
        // legs below fail as clean assertion messages, not an
        // index-out-of-range crash.
        guard loaded.count == 2 else { return }
        // The other fields still round-trip (only `stopped` was stripped).
        XCTAssertEqual(loaded[0].paused, true)
        XCTAssertEqual(loaded[0].autoManaged, false)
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

    func testRemoveOnStoppedRowDropsRecordAndBlobWithoutEngineCall() async throws {
        // The stopped-row remove (2026-12-27 pause/stop fix): the engine
        // call is SKIPPED (no membership to remove — it would throw
        // torrentNotFound; the view-model-level skip is pinned by
        // testRemoveOnStoppedRowSkipsEngineCall), and the persistence half
        // still runs — record + blob go together (the list is the
        // authority; a removed torrent must not come back on the next
        // launch).
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("x".utf8))
        try Data("blob".utf8).write(to: store.resumeBlobURL(id: id))

        try await vm.stop(id: id) // row -> .stopped; ONE engine removal
        let removalsAfterStop = engine.removals.count

        try await vm.remove(id: id, deleteFiles: false)

        XCTAssertEqual(engine.removals.count, removalsAfterStop,
                       "remove on a stopped row makes NO new engine call")
        let reader = TorrentLibraryStore(directory: dir)
        XCTAssertEqual(reader.load().count, 0,
                       "remove drops the stopped record")
        XCTAssertNil(reader.readResumeBlob(id: id),
                     "remove drops the stopped torrent's blob too")
        let rows = await vm.rows
        XCTAssertTrue(rows.isEmpty, "the row is dropped")
    }

    // MARK: Mutation hooks (re-pinned: 2026-12-27 pause/stop fix — the old
    // single testStartStopPauseMirrorTheStateFlags walked stop->start->pause
    // under the OLD semantics; the new sequences are pinned per action, and
    // the stop->start leg is the re-add path with its own test below. The
    // three cannot share one walk: stop removes the torrent from the engine,
    // and FakeEngine's re-add mints a NEW id (the real engine returns the
    // same info-hash), so a post-re-add pause would address an id the fake
    // session no longer knows.)

    func testStopMirrorsTheStoppedFlag() async throws {
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("x".utf8))

        try await vm.stop(id: id)
        let record = try XCTUnwrap(
            TorrentLibraryStore(directory: dir).load().first)
        XCTAssertEqual(record.stopped, true,
                       "Stop sets the app-level stopped flag")
        XCTAssertEqual(record.paused, true,
                       "a stopped record also carries paused=true (kept "
                       + "consistent for any reader that only knows the two "
                       + "old flags)")
        XCTAssertEqual(record.autoManaged, true,
                       "Stop does NOT touch autoManaged — the value at Stop "
                       + "time is kept as-is rather than invented (meaningless "
                       + "without engine presence)")
    }

    func testPauseMirrorsThePausedFlags() async throws {
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("x".utf8))

        try await vm.pause(id: id)
        let record = try XCTUnwrap(
            TorrentLibraryStore(directory: dir).load().first)
        XCTAssertEqual(record.paused, true, "Pause pauses")
        XCTAssertEqual(record.autoManaged, false,
                       "Pause takes the torrent out of the queue manager's "
                       + "hands (setAutoManage(false) — the OLD stop sequence, "
                       + "now Pause's)")
        XCTAssertEqual(record.stopped, false,
                       "Pause is an in-engine hold — not the app-level Stopped")
    }

    func testStartOnStoppedReAddsFromTheRecordAndMirrorsRunning() async throws {
        // The re-add path's persistence half: start on a stopped row
        // re-adds from the record (source + blob, paused: false), enforces
        // running via resume(), and flips the record back to running.
        // (FakeEngine mints a NEW id on the re-add — the real engine returns
        // the same info-hash; the ADD's options are the proof, same
        // discipline as the restore tests.)
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let blob = Data("fastresume".utf8)
        let id = try await vm.add(torrentData: Data("x".utf8))
        try blob.write(to: store.resumeBlobURL(id: id))
        try await vm.stop(id: id)

        try await vm.start(id: id)

        // The re-add reached the engine with the record's source and the
        // persisted blob, paused: false (the second add; the first is the
        // original add).
        XCTAssertEqual(engine.addedData.count, 2,
                       "start-on-stopped must re-add (a second add)")
        XCTAssertEqual(engine.addedData[1], Data("x".utf8))
        XCTAssertEqual(engine.addedResumeData[1], blob,
                       "the re-add carries the persisted resume blob")
        XCTAssertEqual(engine.addedPaused[1], false,
                       "the re-add asks for a RUNNING torrent")
        // The fresh engine torrent got the resume() enforcement (the bridge
        // ORs a blob's paused flag on re-add and never clears it). The
        // fake's second add is "fake-2" (its id counter — the real engine
        // would return the same info-hash as the original).
        XCTAssertEqual(engine.fakeTorrent("fake-2")?.recordedCalls, ["resume"],
                       "the re-added torrent is enforced running")

        // The row: back to unknown state (nil = poll ON), honest-zero rates.
        let rows = await vm.rows
        XCTAssertEqual(rows.count, 1, "the row SURVIVES the start (same id)")
        XCTAssertEqual(rows.first?.id, id)
        XCTAssertNil(rows.first?.state,
                     "the row's state returns to unknown until a refresh "
                     + "observes the re-added torrent")

        // The record: running again.
        let record = try XCTUnwrap(
            TorrentLibraryStore(directory: dir).load().first)
        XCTAssertEqual(record.stopped, false, "Start leaves the stopped state")
        XCTAssertEqual(record.paused, false, "Start resumes")
    }

    func testStartOnEngineTorrentStillJustResumes() async throws {
        // The non-stopped start path is UNCHANGED: an engine-held torrent
        // gets resume() and the paused flag flips — no re-add, no removal.
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("x".utf8))
        guard let torrent = engine.fakeTorrent(id) else {
            XCTFail("the session has no torrent \(id)"); return
        }

        try await vm.start(id: id)
        XCTAssertEqual(torrent.recordedCalls, ["resume"])
        XCTAssertTrue(engine.addedData.count == 1, "no re-add")
        XCTAssertTrue(engine.removals.isEmpty, "no removal")
        let record = try XCTUnwrap(
            TorrentLibraryStore(directory: dir).load().first)
        XCTAssertEqual(record.paused, false)
        XCTAssertEqual(record.stopped, false)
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
        // A PAUSED record (held: paused && not auto-managed — the new
        // Pause's persisted shape) re-applies autoManage(false); paused
        // records do NOT get resume() (that would undo the pause).
        let torrent = try XCTUnwrap(engine.fakeTorrent(rows.first?.id ?? ""))
        XCTAssertEqual(torrent.recordedCalls, ["setAutoManage(false)"],
                       "the held (out-of-queue-manager) intent is re-applied; "
                       + "a paused torrent must NOT be resumed")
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

    func testRestoreOfAStoppedRecordRestoresAStoppedRowWithoutEngineAdd() async throws {
        // The restart-stays-stopped semantics (2026-12-27 pause/stop fix):
        // a stopped record restores as a `.stopped` ROW with NO engine add —
        // a restart must not quietly re-queue a torrent the user Stopped.
        // The row carries the record's name; progress degrades to the 0.0
        // honest default (the record persists no progress — documented).
        let engine = FakeEngine()
        try Data("fastresume".utf8).write(to: store.resumeBlobURL(id: "id-1"))
        store.save([TorrentLibraryRecord(
            id: "id-1", source: .torrentFile(Data("bytes".utf8)),
            savePath: dir, name: "demo", paused: true, autoManaged: false,
            stopped: true)])

        let vm = await viewModel(engine: engine)
        let restored = await vm.restoreLibrary()

        XCTAssertEqual(restored, 1,
                       "a stopped record COUNTS as restored (the library view "
                       + "is restored — just not to the engine)")
        XCTAssertTrue(engine.addedData.isEmpty,
                      "NO engine add — a stopped torrent stays out of the "
                      + "engine's view across the restart")
        let rows = await vm.rows
        XCTAssertEqual(rows.count, 1)
        // The row keeps the RECORD's id (no engine id was minted).
        XCTAssertEqual(rows.first?.id, "id-1")
        XCTAssertEqual(rows.first?.state, .stopped,
                       "the row restores in the .stopped state directly")
        XCTAssertEqual(rows.first?.name, "demo",
                       "the name comes from the record")
        XCTAssertEqual(rows.first?.progress, 0.0,
                       "the documented degradation: the record persists no "
                       + "progress (the true value lives in the resume blob, "
                       + "read through the engine once Started)")

        // A refresh pass must NOT drop or overwrite the stopped row (the
        // stopped guards — the row is absent from the engine snapshot by
        // definition).
        await vm.refreshStatuses()
        let rowsAfterRefresh = await vm.rows
        XCTAssertEqual(rowsAfterRefresh.count, 1,
                       "the stopped row survives refresh passes")
        XCTAssertEqual(rowsAfterRefresh.first?.state, .stopped)
    }

    // MARK: Quit-path snapshot

    func testPersistTorrentStatesSnapshotsStatesSavesBlobsAndWritesDisk() async throws {
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        let torrent = try XCTUnwrap(engine.fakeTorrent(id))
        // The live session says: named, paused (held: not auto-managed).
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

    func testPersistTorrentStatesKeepsAStoppedRecordExactlyAsStopWroteIt() async throws {
        // The quit path vs a STOPPED record (2026-12-27 pause/stop fix):
        // the record has NO engine presence, so the status refresh's lookup
        // misses and the `guard ... else { continue }` keeps it EXACTLY as
        // Stop wrote it (stopped=true, paused=true) — the quit path never
        // un-stops or re-queues it. The blob-save loop skips it the same
        // way: its blob is already on disk from the Stop itself (exactly
        // ONE saveResumeData on the torrent's log — Stop's, not the quit
        // path's).
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("bytes".utf8))
        let torrent = try XCTUnwrap(engine.fakeTorrent(id))
        try Data("blob".utf8).write(to: store.resumeBlobURL(id: id))

        try await vm.stop(id: id) // record: stopped=true, paused=true
        XCTAssertEqual(torrent.recordedCalls, ["saveResumeData"],
                       "precondition: Stop saved the blob")

        let persisted = await vm.persistTorrentStates()

        XCTAssertEqual(persisted.count, 1)
        let record = try XCTUnwrap(persisted.first)
        XCTAssertEqual(record.stopped, true,
                       "the quit path never un-stops a stopped record")
        XCTAssertEqual(record.paused, true)
        XCTAssertEqual(record.autoManaged, true,
                       "autoManaged is kept as-is (the add-time value — Stop "
                       + "does not invent one)")
        XCTAssertEqual(torrent.recordedCalls, ["saveResumeData"],
                       "persist requests NO new blob save for the stopped "
                       + "torrent (no engine presence; its blob is Stop's)")
        // The on-disk truth, read through a SECOND store instance.
        let reader = TorrentLibraryStore(directory: dir)
        XCTAssertEqual(reader.load().first?.stopped, true)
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