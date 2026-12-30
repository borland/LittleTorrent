import XCTest
@testable import LittleTorrent

// The persisted torrent library's unit-test surface.
//
// Durability discipline: the honest check is a CROSS-INSTANCE one — a
// second store over the same directory/suite observes what the first
// wrote. Every round-trip test here loads through a SECOND
// TorrentLibraryStore instance, never the one that saved, and never
// races a file-mtime/on-disk-plist window (a plain file write has
// completed when the call returns — that is precisely why the library
// is a file store and not UserDefaults).
//
// The quit-path half (AppSessionHolder.persistForTermination) is covered
// in AppSessionHolderTests.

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

    func testLibraryJSONWithoutTheEvolvedKeysDecodesWithDefaults() throws {
        // Schema evolution: a library.json written BEFORE the `stopped`
        // / `forceStarted` fields existed must still decode — both
        // default to false (an old library only ever held in-engine,
        // never-force-started torrents). Without the decode-defaulting
        // custom Codable, the missing REQUIRED key would make the WHOLE
        // file undecodable and load()'s corruption rule would drop the
        // user's entire list.
        //
        // Built the honest way: save through the store (new format, key
        // present), then strip the key with JSONSerialization
        // (format-agnostic — no hand-written JSON to drift from the
        // encoder) and read back through a SECOND store instance.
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
            XCTAssertNotNil(array[index]["forceStarted"],
                            "precondition: the new format writes the key")
            array[index].removeValue(forKey: "stopped")
            array[index].removeValue(forKey: "forceStarted")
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
        // A decode-default regression degrades the list to empty. Stop
        // HERE so the indexed legs below fail as clean assertion
        // messages, not an index-out-of-range crash.
        guard loaded.count == 2 else { return }
        // The other fields still round-trip (only the evolved keys were
        // stripped).
        XCTAssertEqual(loaded[0].paused, true)
        XCTAssertEqual(loaded[0].autoManaged, false)
        XCTAssertTrue(loaded.allSatisfy { !$0.forceStarted },
                      "a record without the key decodes forceStarted=false")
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
        // The stopped-row remove: the engine call is SKIPPED (no
        // membership to remove — it would throw torrentNotFound; the
        // view-model-level skip is pinned by
        // testRemoveOnStoppedRowSkipsEngineCall), and the persistence
        // half still runs — record + blob go together (a removed torrent
        // must not come back on the next launch).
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

    // MARK: Mutation hooks
    //
    // Stop/pause/start-on-stopped are pinned per action, not as one
    // stop->start->pause walk: stop removes the torrent from the engine,
    // and FakeEngine's re-add mints a NEW id (the real engine returns
    // the same info-hash), so a post-re-add pause would address an id
    // the fake session no longer knows.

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

    func testForceStartMirrorsTheFlags() async throws {
        // forceStart's record mirror: running (paused=false) AND out of
        // the queue manager's hands (autoManaged=false) — the exact pair
        // restoreLibrary re-applies at launch, which is WHY force start
        // survives an app restart. stopped stays false (force start is an
        // in-engine state, not the app-level Stopped).
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("x".utf8))

        try await vm.forceStart(id: id)
        let record = try XCTUnwrap(
            TorrentLibraryStore(directory: dir).load().first)
        XCTAssertEqual(record.paused, false,
                       "force start runs the torrent — not paused")
        XCTAssertEqual(record.autoManaged, false,
                       "force start takes the torrent out of the queue "
                       + "manager's hands (the restart-restorable pair)")
        XCTAssertEqual(record.stopped, false,
                       "force start is an in-engine state — the torrent "
                       + "STAYS in the engine's view")
        XCTAssertEqual(record.forceStarted, true,
                       "the durable marker: a restart re-applies the same "
                       + "pair WITHOUT consuming it, and Stop->Start reads "
                       + "it to restore the normal queue-managed state")
        XCTAssertTrue(engine.removals.isEmpty,
                      "force start keeps engine membership — no removal")
    }

    func testMoveToTopLeavesTheRecordUntouched() async throws {
        // moveToTop's persistence honesty: libtorrent does NOT persist
        // queue positions (the resume blob carries no position key), so
        // the move is the engine's running-session fact and NOT an
        // app-level intent — the record must be byte-identical before and
        // after the move. A mutation that invented a record field (or
        // mirrored paused/autoManaged off the move) fails here: the whole
        // record is Equatable, so ANY field drift trips the pin.
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let id = try await vm.add(torrentData: Data("x".utf8))
        let before = try XCTUnwrap(
            TorrentLibraryStore(directory: dir).load().first)

        try await vm.moveToTop(id: id)

        let after = try XCTUnwrap(
            TorrentLibraryStore(directory: dir).load().first)
        XCTAssertEqual(after, before,
                       "move to top must not write the library record — "
                       + "the queue position is the engine's fact")
        XCTAssertTrue(engine.removals.isEmpty,
                      "move to top keeps engine membership — no removal")
    }

    func testStartOnStoppedReAddsFromTheRecordAndMirrorsRunning() async throws {
        // The re-add path's persistence half: start on a stopped row
        // re-adds from the record (source + blob, paused: false), enforces
        // running via resume(), and flips the record back to running.
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let blob = Data("fastresume".utf8)
        let id = try await vm.add(torrentData: Data("x".utf8))
        try blob.write(to: store.resumeBlobURL(id: id))
        try await vm.stop(id: id)

        try await vm.start(id: id)

        // The second add is the re-add (the first is the original).
        XCTAssertEqual(engine.addedData.count, 2,
                       "start-on-stopped must re-add (a second add)")
        XCTAssertEqual(engine.addedData[1], Data("x".utf8))
        XCTAssertEqual(engine.addedResumeData[1], blob,
                       "the re-add carries the persisted resume blob")
        XCTAssertEqual(engine.addedPaused[1], false,
                       "the re-add asks for a RUNNING torrent")
        // The fresh torrent got the resume() enforcement ONLY (the fake's
        // second add is "fake-2", its id counter). Auto-manage is
        // deliberately NOT re-issued: a stopped record cannot distinguish a
        // force-started torrent from a user-paused one (both stop with
        // autoManaged == false), and setAutoManage(true) would re-queue a
        // torrent the user deliberately paused. The resume leg closes the
        // blob's paused-flag leak (the bridge ORs it on re-add and never
        // clears it).
        XCTAssertEqual(engine.fakeTorrent("fake-2")?.recordedCalls,
                       ["resume"],
                       "the re-added torrent is enforced running; auto-manage "
                       + "is left untouched")

        // The row: back to unknown state (nil = poll ON), honest-zero rates.
        let rows = await vm.rows
        XCTAssertEqual(rows.count, 1, "the row SURVIVES the start (same id)")
        XCTAssertEqual(rows.first?.id, id)
        XCTAssertNil(rows.first?.state,
                     "the row's state returns to unknown until a refresh "
                     + "observes the re-added torrent")

        let record = try XCTUnwrap(
            TorrentLibraryStore(directory: dir).load().first)
        XCTAssertEqual(record.stopped, false, "Start leaves the stopped state")
        XCTAssertEqual(record.paused, false, "Start resumes")
    }

    func testStartOnUserPausedStoppedDoesNotReQueue() async throws {
        // REGRESSION (force-start review): a torrent the user PAUSED then
        // STOPPED then STARTED must NOT come back auto-managed. Pause
        // clears auto-manage AND the forceStarted marker (a deliberate
        // hold supersedes any earlier force), Stop keeps both as-is, so
        // start(id:) on the stopped row re-adds with resume() ONLY —
        // re-issuing setAutoManage(true) here would silently re-queue a
        // torrent the user deliberately took out of queue management.
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let blob = Data("fastresume".utf8)
        let id = try await vm.add(torrentData: Data("x".utf8))
        try blob.write(to: store.resumeBlobURL(id: id))
        try await vm.pause(id: id)
        try await vm.stop(id: id)

        try await vm.start(id: id)

        // The re-add (fake-2) got resume() and NOTHING else — no
        // setAutoManage call in either direction.
        XCTAssertEqual(engine.fakeTorrent("fake-2")?.recordedCalls,
                       ["resume"],
                       "start-on-stopped must not touch auto-manage")
        let record = try XCTUnwrap(
            TorrentLibraryStore(directory: dir).load().first)
        XCTAssertEqual(record.autoManaged, false,
                       "a deliberately-paused torrent is NOT re-queued by "
                       + "Start — the record keeps autoManaged false")
        XCTAssertEqual(record.forceStarted, false,
                       "Pause cleared the marker — the deliberate hold "
                       + "supersedes any earlier force start")
        XCTAssertEqual(record.paused, false, "Start resumes")
        XCTAssertEqual(record.stopped, false, "Start leaves the stopped state")
    }

    func testStartOnForceStartedStoppedRestoresNormalAndConsumesMarker() async throws {
        // Bullet 2, verbatim: force-start → stop → start comes back in
        // the NORMAL queue-managed state, and the marker is CONSUMED by
        // the explicit Start (Stop preserved it; a plain restart would
        // not consume it — see the restore test).
        let engine = FakeEngine()
        let vm = await viewModel(engine: engine)
        let blob = Data("fastresume".utf8)
        let id = try await vm.add(torrentData: Data("x".utf8))
        try blob.write(to: store.resumeBlobURL(id: id))
        try await vm.forceStart(id: id)
        try await vm.stop(id: id)

        // Bullet 1: Stop of a force-started torrent is the SAME as any
        // Stop — held locally, marker PRESERVED for the Start to consume.
        var record = try XCTUnwrap(
            TorrentLibraryStore(directory: dir).load().first)
        XCTAssertEqual(record.stopped, true)
        XCTAssertEqual(record.forceStarted, true,
                       "Stop preserves the forceStarted marker")

        try await vm.start(id: id)

        // The re-add (fake-2) restored the NORMAL state: auto-manage ON
        // then resume.
        XCTAssertEqual(engine.fakeTorrent("fake-2")?.recordedCalls,
                       ["setAutoManage(true)", "resume"],
                       "a force-started stopped torrent is restored to the "
                       + "normal queue-managed state on Start")
        record = try XCTUnwrap(
            TorrentLibraryStore(directory: dir).load().first)
        XCTAssertEqual(record.stopped, false, "Start leaves the stopped state")
        XCTAssertEqual(record.paused, false, "Start resumes")
        XCTAssertEqual(record.autoManaged, true,
                       "the record agrees with the restored engine state")
        XCTAssertEqual(record.forceStarted, false,
                       "the explicit Start CONSUMES the marker — a second "
                       + "Stop->Start is the plain user path, not a second "
                       + "restore")
    }

    func testStartOnEngineTorrentStillJustResumes() async throws {
        // The non-stopped start path: an engine-held torrent gets
        // resume() and the paused flag flips — no re-add, no removal.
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
        // With no store, add/remove/start/stop/pause run and persist
        // nothing.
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
        // A PAUSED record (held: paused && not auto-managed) re-applies
        // autoManage(false); paused records do NOT get resume() (that
        // would undo the pause).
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

    func testRestoreOfAForceStartedRecordKeepsTheMarker() async throws {
        // Restart symmetry: a force-started (not stopped) record is
        // re-added with the same pair (setAutoManage(false)+resume) and
        // the marker SURVIVES the restart — only an explicit Start on a
        // stopped row consumes it.
        let engine = FakeEngine()
        store.save([TorrentLibraryRecord(
            id: "id-1", source: .magnet("magnet:?xt=urn:btih:ABC"),
            savePath: dir, name: "", paused: false, autoManaged: false,
            forceStarted: true)])

        let vm = await viewModel(engine: engine)
        let restored = await vm.restoreLibrary()

        XCTAssertEqual(restored, 1)
        let rows = await vm.rows
        let torrent = try XCTUnwrap(engine.fakeTorrent(rows.first?.id ?? ""))
        XCTAssertEqual(torrent.recordedCalls,
                       ["setAutoManage(false)", "resume"],
                       "restart re-applies the force-started pair — the "
                       + "torrent comes back running and out of the queue "
                       + "manager's hands")
        let record = try XCTUnwrap(
            TorrentLibraryStore(directory: dir).load().first)
        XCTAssertEqual(record.forceStarted, true,
                       "the restart path does NOT consume the marker")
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
        // Restart-stays-stopped: a stopped record restores as a
        // `.stopped` ROW with NO engine add — a restart must not quietly
        // re-queue a torrent the user Stopped. The row carries the
        // record's name; progress degrades to the 0.0 honest default (the
        // record persists no progress).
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
        // The quit path vs a STOPPED record: the record has NO engine
        // presence, so the status refresh's lookup misses and the
        // `guard ... else { continue }` keeps it EXACTLY as Stop wrote it
        // (stopped=true, paused=true) — the quit path never un-stops or
        // re-queues it. The blob-save loop skips it the same way: its
        // blob is already on disk from the Stop itself (exactly ONE
        // saveResumeData on the torrent's log — Stop's, not the quit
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