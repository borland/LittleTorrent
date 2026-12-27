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
    /// `library` (quit/restart persistence requirement, RESTRUCTURED by the
    /// 2026-12-27 pause/stop fix): the persisted torrent library survives a
    /// full engine teardown/rebuild — the quit-path snapshot, the
    /// cross-instance read, and the restore side — against the REAL
    /// LibTorrentEngine over temp dirs. The GUI quit path
    /// (applicationShouldTerminate) and the process boundary are proven
    /// interactively (osascript); what this scenario pins is the machinery
    /// underneath: persist → stop → NEW engine instance → restore, now
    /// across THREE sessions because Stop changed meaning (it is the
    /// app-level removal, so its persistence story spans a restart too).
    ///
    /// Checks:
    ///  1. `pause-canary` — add test1.torrent through the view model, PAUSE
    ///     it (the NEW Pause: setAutoManage(false)+pause — bounded poll with
    ///     a non-paused baseline first): the row must read `.paused`, NEVER
    ///     `.queued` — the user's original bug ("pause re-queues") is
    ///     exactly the bare-pause shape, so this canary is the fix's core
    ///     proof against the REAL libtorrent state mapping.
    ///  2. `persist-paused` — `persistTorrentStates()` after the pause,
    ///     asserted through a SECOND store instance over the same directory
    ///     (the cross-instance durability pattern decisions.md mandates —
    ///     never a file-mtime race): the record count, id, paused=true,
    ///     autoManaged=false, name "test1", source == the fixture's exact
    ///     bytes, savePath == the temp save dir; plus the engine's resume
    ///     blob `<id>.resume` exists with size > 0 (the quit-path
    ///     saveResumeData landed).
    ///  3. `restore-paused` — engine.stop(), then a FRESH LibTorrentEngine
    ///     over the SAME resume dir; a second view model with a second
    ///     store instance calls `restoreLibrary()`: exactly one row comes
    ///     back, and a bounded poll observes its state `.paused` with
    ///     autoManaged false — the pause survived the restart. NO network
    ///     dependence: a paused torrent with resume data settles
    ///     deterministically (peers are never required for this).
    ///  4. `stop-stopped` — on the RESTORED (paused) torrent, the NEW
    ///     Stop: bounded poll proves the row reads `.stopped` ACROSS a
    ///     refresh pass (the stopped-row guards in refreshStatuses — the
    ///     torrent is gone from the engine, and a generic pass would drop
    ///     the row; this is the guard proven against the REAL engine), the
    ///     persisted record carries stopped=true + paused=true (third
    ///     store instance — cross-instance), and the torrent's FILES are
    ///     still on disk under saveDir (Stop never deletes files).
    ///  5. `restore-stopped` — engine.stop(), a THIRD fresh engine + view
    ///     model + store instance: `restoreLibrary()` restores the stopped
    ///     record as a `.stopped` row WITHOUT an engine add (the
    ///     restart-stays-stopped semantics): restoredCount 1, the row's
    ///     state is `.stopped` immediately, `engine.torrent(id:)` is nil
    ///     (no engine presence), and a refresh pass does NOT drop or
    ///     overwrite the row (the guards again).
    ///
    /// The former check 3 (`remove-clears-library`) moved to XCTest in the
    /// 2026-12-26 trim: TorrentListViewModelLibraryTests'
    /// testRemoveDeletesTheRecordAndBlob proves the view-model remove drops
    /// the persisted record AND its blob (cross-instance), and the real
    /// engine's remove-emptying-the-session leg is `addremove`'s `remove`
    /// check. The scenario still removes the restored torrent — as CLEANUP,
    /// not as a reported check; on the stopped row that cleanup exercises
    /// the remove-on-stopped path (the engine call is skipped — a throw
    /// there would fail the scenario through the catch).
    ///
    /// Timing: three engine start/stops (~1 s each) + bounded polls (2.0 s
    /// ceilings, typically resolving < 0.5 s) + the persist budget (2 s
    /// cap) — worst case ~12 s, under the 15 s pump bound and the 20 s
    /// watchdog; the ceilings are failure evidence only, never a pass
    /// risk. Threading: the `waitForMainActorFlag` pattern (2f), never
    /// DispatchSemaphore.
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

                // ---- Session 1: add, PAUSE (canary), persist ----------------------
                let engine1 = LibTorrentEngine()
                try await engine1.start(settings: SessionSettings(
                    savePath: saveDir, resumeDirectory: resumeDir))
                let store1 = TorrentLibraryStore(directory: resumeDir)
                let vm = await TorrentListViewModel(
                    engine: engine1, savePathProvider: { saveDir }, libraryStore: store1)
                await vm.attach()

                let id = try await vm.add(torrentData: fixtureData)

                // Baseline first (the bounded-poll baseline pattern): the
                // state before Pause must NOT already be .paused, or the
                // canary would prove nothing about the pause semantics.
                var baselineOK = false
                var baselineState = "nil"
                var waited = 0.0
                while waited < 2.0 {
                    await vm.refreshStatuses()
                    let rows = await vm.rows
                    if let state = rows.first(where: { $0.id == id })?.state {
                        baselineState = stateName(state)
                        if state != .paused {
                            baselineOK = true
                            break
                        }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }
                try await vm.pause(id: id)

                // Check 1: pause-canary — the NEW Pause must read .paused
                // (setAutoManage(false) clears the auto-managed flag, so
                // libtorrent's state mapping can never read .queued here).
                // The user's bug was "pause re-queues": this is the fix's
                // core proof against the REAL engine.
                var pauseOK = false
                var pausedState = "nil"
                waited = 0
                while waited < 2.0 {
                    await vm.refreshStatuses()
                    let rows = await vm.rows
                    if let state = rows.first(where: { $0.id == id })?.state {
                        pausedState = stateName(state)
                        if state == .paused { pauseOK = true; break }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }
                let canaryOK = baselineOK && pauseOK
                report(scenario, "pause-canary", passed: canaryOK,
                       detail: "id=\(id) baselineState=[\(baselineState)] want [not paused] "
                             + "afterPauseState=[\(pausedState)] want paused waitedS=\(seconds(waited))")
                ok = ok && canaryOK

                // The quit-path snapshot (2 s budget cap — the blob is
                // already on disk from the engine's auto-persist; the cap
                // only bounds a non-responsive engine's alert).
                let persisted = await vm.persistTorrentStates(resumeSaveBudget: 2)

                // ---- Check 2: persist-paused (CROSS-INSTANCE read) ---------------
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
                    && record?.stopped == false
                    && record?.name == "test1"
                    && record?.source == .torrentFile(fixtureData)
                    && record.map({ normalizedSavePath($0.savePath) })
                        == normalizedSavePath(saveDir)
                    && blobSize > 0
                report(scenario, "persist-paused", passed: persistOK,
                       detail: "id=\(id) recordsLoaded=\(loaded.count) want 1 "
                             + "idMatch=\(record?.id == id) paused=\(boolText(record?.paused)) want true "
                             + "autoManaged=\(boolText(record?.autoManaged)) want false "
                             + "stopped=\(boolText(record?.stopped)) want false "
                             + "name=[\(record?.name ?? "<none>")] want test1 "
                             + "sourceIsFixtureBytes=\(record?.source == .torrentFile(fixtureData)) "
                             + "savePath=[\(record.map { normalizedSavePath($0.savePath) } ?? "<none>")] "
                             + "blob=[\(blobURL.lastPathComponent)] size=\(blobSize)B want >0 "
                             + "waitedS=\(seconds(waited))")
                ok = ok && persistOK

                await engine1.stop()

                // ---- Session 2: FRESH engine, restore-paused, then STOP ------------
                let engine2 = LibTorrentEngine()
                try await engine2.start(settings: SessionSettings(
                    savePath: saveDir, resumeDirectory: resumeDir))
                let vm2 = await TorrentListViewModel(
                    engine: engine2, savePathProvider: { saveDir }, libraryStore: store2)
                await vm2.attach()

                let restoredCount = await vm2.restoreLibrary()
                let rowsAtRestore = await vm2.rows
                let rowBack = rowsAtRestore.contains { $0.id == id }

                // Check 3: restore-paused — the restored torrent must settle
                // on .paused (its persisted state) — no peers required,
                // deterministic.
                var restorePausedOK = false
                var restoreAutoManaged: Bool?
                var restoreState = "nil"
                waited = 0
                while waited < 2.0 {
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

                // Check 4: stop-stopped — the NEW Stop on the restored
                // torrent: saveResumeData + removeTorrent. The row must read
                // .stopped ACROSS a refresh pass (the stopped-row guards —
                // the torrent is gone from the engine; a generic pass would
                // drop the row), and the record (read through a THIRD store
                // instance) must carry stopped=true + paused=true.
                //
                // File-keeping proof: a snapshot of saveDir's RECURSIVE
                // contents is taken BEFORE the stop, and the after-set must
                // be a SUPERSET of it — Stop deletes nothing that was there.
                // NON-VACUITY fixture (the addremove scenario's partproof
                // precedent): a real file is pre-written into saveDir BEFORE
                // the snapshot, so the subset check has a guaranteed member
                // even when the torrent's own files were never allocated (a
                // torrent paused before its first check may hold none — a
                // bare subset check over an empty dir would pass without
                // proving anything). An engine that deleted the save dir's
                // contents on a deleteFiles:false removal drops the fixture
                // and fails this check. The deleteFiles:false PASS-THROUGH
                // itself is pinned at unit level (FakeEngine records the
                // flag).
                let saveDirContents = {
                    guard let enumerator = FileManager.default.enumerator(
                        at: saveDir, includingPropertiesForKeys: nil)
                    else { return Set<String>() }
                    var paths = Set<String>()
                    for case let url as URL in enumerator { paths.insert(url.path) }
                    return paths
                }
                let keepFile = saveDir
                    .appendingPathComponent("stop-keeps-this-file.dat")
                try Data("fixture: Stop must not delete this".utf8)
                    .write(to: keepFile)
                let filesBeforeStop = saveDirContents()
                try await vm2.stop(id: id)

                var stopStoppedOK = false
                var stoppedRowState = "nil"
                waited = 0
                while waited < 2.0 {
                    await vm2.refreshStatuses()
                    let rows = await vm2.rows
                    if let state = rows.first(where: { $0.id == id })?.state {
                        stoppedRowState = stateName(state)
                        if state == .stopped { stopStoppedOK = true; break }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }
                let store3 = TorrentLibraryStore(directory: resumeDir)
                let stoppedRecord = store3.load().first
                let filesAfterStop = saveDirContents()
                let nothingDeleted = filesBeforeStop.isSubset(of: filesAfterStop)
                // The fixture's own survival, named explicitly (the subset
                // rule already covers it — this makes the evidence read it).
                // fileExists, NOT a set-membership check: the enumerator
                // hands back symlink-RESOLVED paths (/private/var/... under
                // TMPDIR's /var symlink) while keepFile.path is the raw
                // form — neither resolvingSymlinksInPath nor
                // standardizingPath resolves the LEADING symlink on this
                // host (probed 2026-12-27), so membership would compare
                // two different spellings of the same path. fileExists
                // is format-independent; the subset rule (both sides from
                // the enumerator, one spelling) stays the broader proof.
                let fixtureSurvived = FileManager.default.fileExists(
                    atPath: keepFile.path)
                let stopOK = stopStoppedOK
                    && stoppedRecord?.stopped == true
                    && stoppedRecord?.paused == true
                    && nothingDeleted
                    && fixtureSurvived
                report(scenario, "stop-stopped", passed: stopOK,
                       detail: "id=\(id) "
                             + "rowStateAfterRefresh=[\(stoppedRowState)] want stopped (guards held) "
                             + "recordStopped=\(boolText(stoppedRecord?.stopped)) want true "
                             + "recordPaused=\(boolText(stoppedRecord?.paused)) want true "
                             + "saveDirEntriesBefore=\(filesBeforeStop.count) after=\(filesAfterStop.count) "
                             + "nothingDeleted=\(boolText(nothingDeleted)) want true "
                             + "fixtureSurvived=\(boolText(fixtureSurvived)) want true "
                             + "waitedS=\(seconds(waited))")
                ok = ok && stopOK

                await engine2.stop()

                // ---- Session 3: FRESH engine, restore-stays-stopped ----------------
                // The stopped record must restore as a .stopped ROW WITHOUT
                // an engine add (restart-stays-stopped), and a refresh pass
                // must not drop or overwrite it (the guards again).
                let engine3 = LibTorrentEngine()
                try await engine3.start(settings: SessionSettings(
                    savePath: saveDir, resumeDirectory: resumeDir))
                let store4 = TorrentLibraryStore(directory: resumeDir)
                let vm3 = await TorrentListViewModel(
                    engine: engine3, savePathProvider: { saveDir }, libraryStore: store4)
                await vm3.attach()

                let restoredStoppedCount = await vm3.restoreLibrary()
                let rowsAfterStoppedRestore = await vm3.rows
                let stoppedRow = rowsAfterStoppedRestore.first(where: { $0.id == id })
                let stoppedRowStateNow = stoppedRow.flatMap { $0.state }.map(stateName) ?? "nil"
                let noEnginePresence = await engine3.torrent(id: id) == nil

                // A refresh pass must NOT drop or overwrite the stopped row.
                await vm3.refreshStatuses()
                let rowsAfterRefresh = await vm3.rows
                let stoppedRowAfterRefresh = rowsAfterRefresh.first(where: { $0.id == id })
                let survivedRefresh = stoppedRowAfterRefresh?.state == .stopped

                let stoppedRestoreOK = restoredStoppedCount == 1
                    && stoppedRow?.state == .stopped
                    && stoppedRow?.name == "test1"
                    && noEnginePresence && survivedRefresh
                report(scenario, "restore-stopped", passed: stoppedRestoreOK,
                       detail: "id=\(id) restoredCount=\(restoredStoppedCount) want 1 "
                             + "rowState=[\(stoppedRowStateNow)] want stopped "
                             + "rowName=[\(stoppedRow?.name ?? "<none>")] want test1 "
                             + "engineHasTorrent=\(boolText(!noEnginePresence)) want false "
                             + "survivedRefresh=[\(boolText(survivedRefresh))] want true")
                ok = ok && stoppedRestoreOK

                // Cleanup (NOT a reported check — the 2026-12-26 trim moved
                // remove-clears-library to XCTest, see the doc comment):
                // drop the stopped row through the view model so the session
                // ends clean before teardown. On a stopped row this
                // exercises the remove-on-stopped path (the engine call is
                // skipped — a throw there fails the scenario via the catch).
                try await vm3.remove(id: id, deleteFiles: false)

                await engine3.stop()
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

