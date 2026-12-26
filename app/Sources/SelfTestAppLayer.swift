import Foundation

// libraryScenario — new scenarios of this functionality go here, and get
// registered in SelfTest.swift's registry.
//
// 2026-12-26 selftest trim: `appenvScenario`, `viewmodelScenario`,
// `uistateScenario` and `savepathScenario` were retired from this file —
// their check inventory moved to XCTest (app/Tests/: AppEnvironmentTests'
// directory-resolution + settings-flow legs, TorrentListViewModelTests'
// add/remove/refresh/provider legs + the new event-wake-up +
// polling-timer tests, RowPresentationTests' presentation legs) or is
// proven by the retained scenarios (`alerts` for the real event delivery,
// `addremove` for the real status facts, `scriptingeA` for the AE-level
// bootstrap + start/stop). What remains here is the one leg that needs
// the REAL engine across a teardown/rebuild.

extension SelfTest {
    /// `library` (quit/restart persistence requirement): the persisted
    /// torrent library survives a full engine teardown/rebuild — the
    /// quit-path snapshot, the cross-instance read, and the restore side —
    /// against the REAL LibTorrentEngine over temp dirs. The GUI quit path
    /// (applicationShouldTerminate) and the process boundary are proven
    /// interactively (osascript); what this scenario pins is the machinery
    /// underneath: persist → stop → NEW engine instance → restore.
    ///
    /// Checks:
    ///  1. `persist` — add test1.torrent through the view model, hard-stop
    ///     it (Stop: setAutoManage(false)+pause — state `.paused`, bounded
    ///     poll with a non-paused baseline first), then
    ///     `persistTorrentStates()`. Asserted through a SECOND store
    ///     instance over the same directory (the cross-instance durability
    ///     pattern decisions.md mandates — never a file-mtime race): the
    ///     record count, id, paused=true, autoManaged=false, name "test1",
    ///     source == the fixture's exact bytes, savePath == the temp save
    ///     dir; plus the engine's resume blob `<id>.resume` exists with
    ///     size > 0 (the quit-path saveResumeData landed).
    ///  2. `restore-paused` — engine.stop(), then a FRESH LibTorrentEngine
    ///     over the SAME resume dir; a second view model with a second
    ///     store instance calls `restoreLibrary()`: exactly one row comes
    ///     back, and a bounded poll observes its state `.paused` with
    ///     autoManaged false — the hard stop survived the restart. NO
    ///     network dependence: a paused torrent with resume data settles
    ///     deterministically (peers are never required for this).
    ///
    /// The former check 3 (`remove-clears-library`) moved to XCTest in the
    /// 2026-12-26 trim: TorrentListViewModelLibraryTests'
    /// testRemoveDeletesTheRecordAndBlob proves the view-model remove drops
    /// the persisted record AND its blob (cross-instance), and the real
    /// engine's remove-emptying-the-session leg is `addremove`'s `remove`
    /// check. The scenario still removes the restored torrent — as CLEANUP,
    /// not as a reported check.
    ///
    /// Timing: two engine start/stops (~1 s each) + bounded polls (3 s +
    /// 3 s) + the persist budget — worst case ~11 s, under the 15 s pump
    /// bound and the 20 s watchdog. Threading: the `waitForMainActorFlag`
    /// pattern (2f), never DispatchSemaphore.
    static func libraryScenario(_ scenario: String) -> Bool {
        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fileFixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("test1.torrent")

        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-library-\(UUID().uuidString)", isDirectory: true)
        let saveDir = baseDir.appendingPathComponent("save", isDirectory: true)
        let resumeDir = baseDir.appendingPathComponent("resume", isDirectory: true)

        let scenarioFinished = SyncFlag()
        let outcome = SyncFlag()

        Task {
            defer { scenarioFinished.value = true }
            var ok = true
            do {
                try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: saveDir, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: resumeDir, withIntermediateDirectories: true)
                let fixtureData = try Data(contentsOf: fileFixtureURL)

                // ---- Session 1: add, hard-stop, persist ---------------------------
                let engine1 = LibTorrentEngine()
                try await engine1.start(settings: SessionSettings(
                    savePath: saveDir, resumeDirectory: resumeDir))
                let store1 = TorrentLibraryStore(directory: resumeDir)
                let vm = await TorrentListViewModel(
                    engine: engine1, savePathProvider: { saveDir }, libraryStore: store1)
                await vm.attach()

                let id = try await vm.add(torrentData: fixtureData)

                // Baseline first (the bounded-poll baseline pattern): the
                // state before Stop must NOT already be .paused, or the
                // whole scenario would prove nothing about the
                // stop->persist->restore chain.
                var baselineOK = false
                var waited = 0.0
                while waited < 3 {
                    await vm.refreshStatuses()
                    let rows = await vm.rows
                    if let state = rows.first(where: { $0.id == id })?.state,
                       state != .paused {
                        baselineOK = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }
                try await vm.stop(id: id)

                var stoppedOK = false
                var lastState = "nil"
                waited = 0
                while waited < 3 {
                    await vm.refreshStatuses()
                    let rows = await vm.rows
                    if let state = rows.first(where: { $0.id == id })?.state {
                        lastState = stateName(state)
                        if state == .paused { stoppedOK = true; break }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }
                let stopOK = baselineOK && stoppedOK
                report(scenario, "stop-baseline", passed: stopOK,
                       detail: "id=\(id) baselineNotPaused=\(baselineOK) "
                             + "afterStopState=[\(lastState)] want paused waitedS=\(seconds(waited))")
                ok = ok && stopOK

                // The quit-path snapshot.
                let persisted = await vm.persistTorrentStates()

                // ---- Check 1: persist (CROSS-INSTANCE read) -----------------------
                // A SECOND store instance over the same directory — the
                // honest durability check (decisions.md): what instance 1
                // wrote must be what instance 2 reads, with the exact
                // asserted values.
                let store2 = TorrentLibraryStore(directory: resumeDir)
                let loaded = store2.load()
                let record = loaded.first
                let blobURL = store2.resumeBlobURL(id: id)
                let blobSize = (try? blobURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1
                let persistOK = loaded.count == 1 && persisted.count == 1
                    && record?.id == id
                    && record?.paused == true
                    && record?.autoManaged == false
                    && record?.name == "test1"
                    && record?.source == .torrentFile(fixtureData)
                    && record.map({ normalizedSavePath($0.savePath) })
                        == normalizedSavePath(saveDir)
                    && blobSize > 0
                report(scenario, "persist", passed: persistOK,
                       detail: "id=\(id) recordsLoaded=\(loaded.count) want 1 "
                             + "idMatch=\(record?.id == id) paused=\(boolText(record?.paused)) want true "
                             + "autoManaged=\(boolText(record?.autoManaged)) want false "
                             + "name=[\(record?.name ?? "<none>")] want test1 "
                             + "sourceIsFixtureBytes=\(record?.source == .torrentFile(fixtureData)) "
                             + "savePath=[\(record.map { normalizedSavePath($0.savePath) } ?? "<none>")] "
                             + "blob=[\(blobURL.lastPathComponent)] size=\(blobSize)B want >0 "
                             + "waitedS=\(seconds(waited))")
                ok = ok && persistOK

                await engine1.stop()

                // ---- Session 2: FRESH engine, restore ------------------------------
                let engine2 = LibTorrentEngine()
                try await engine2.start(settings: SessionSettings(
                    savePath: saveDir, resumeDirectory: resumeDir))
                let vm2 = await TorrentListViewModel(
                    engine: engine2, savePathProvider: { saveDir }, libraryStore: store2)
                await vm2.attach()

                let restoredCount = await vm2.restoreLibrary()
                let rowsAtRestore = await vm2.rows
                let rowBack = rowsAtRestore.contains { $0.id == id }

                // Bounded poll: the restored torrent must settle on .paused
                // (its persisted state) — no peers required, deterministic.
                var restorePausedOK = false
                var restoreAutoManaged: Bool?
                var restoreState = "nil"
                waited = 0
                while waited < 3 {
                    await vm2.refreshStatuses()
                    let rows = await vm2.rows
                    if let state = rows.first(where: { $0.id == id })?.state {
                        restoreState = stateName(state)
                        if state == .paused {
                            restorePausedOK = true
                            if let torrent = await engine2.torrent(id: id),
                               let status = try? await torrent.status() {
                                restoreAutoManaged = status.autoManaged
                            }
                            break
                        }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }
                let restoreOK = restoredCount == 1 && rowBack
                    && restorePausedOK && restoreAutoManaged == false
                report(scenario, "restore-paused", passed: restoreOK,
                       detail: "id=\(id) restoredCount=\(restoredCount) want 1 "
                             + "rowBack=\(rowBack) expected=true "
                             + "state=[\(restoreState)] want paused "
                             + "autoManaged=\(boolText(restoreAutoManaged)) want false "
                             + "waitedS=\(seconds(waited))")
                ok = ok && restoreOK

                // Cleanup (NOT a reported check — the 2026-12-26 trim moved
                // remove-clears-library to XCTest, see the doc comment):
                // drop the restored torrent through the view model so the
                // session ends clean before teardown.
                try await vm2.remove(id: id, deleteFiles: false)

                await engine2.stop()
                try? FileManager.default.removeItem(at: baseDir)
            } catch {
                report(scenario, "execution", passed: false, detail: "error: \(error)")
                ok = false
            }
            outcome.value = ok
        }

        // Main thread: pump the run loop so @MainActor work (the view model
        // and the engine's event delivery) can run, until the driving Task
        // finishes.
        if !waitForMainActorFlag(scenarioFinished, timeout: 15) {
            report(scenario, "execution", passed: false,
                   detail: "scenario did not finish within 15s")
        }
        return outcome.value
    }

}

