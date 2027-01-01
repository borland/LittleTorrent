import Foundation

// libraryScenario — new scenarios of this functionality go here, and get
// registered in SelfTest.swift's registry.

extension SelfTest {
    /// `library`: the persisted torrent library survives a full engine
    /// teardown/rebuild across three sessions (add, persist, a SIMULATED
    /// legacy paused library, restore-paused, start-from-paused, stop,
    /// restore-stays-stopped), against the real engine over temp dirs.
    /// Bounded-poll ceilings are failure evidence only, never a pass risk.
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

                // ---- Session 1: add, persist, simulate a LEGACY paused library ---
                let engine1 = LibTorrentEngine()
                try await engine1.start(settings: SessionSettings(
                    savePath: saveDir, resumeDirectory: resumeDir))
                let store1 = TorrentLibraryStore(directory: resumeDir)
                let vm = await TorrentListViewModel(
                    engine: engine1, savePathProvider: { saveDir }, libraryStore: store1)
                await vm.attach()

                let id = try await vm.add(torrentData: fixtureData)

                // The first observation: the quit-path snapshot must see a
                // NAMED record ("test1"), and an unobserved row is not
                // ready to persist.
                var baselineOK = false
                var baselineState = "nil"
                var waited = 0.0
                while waited < 2.0 {
                    await vm.refreshStatuses()
                    let rows = await vm.rows
                    if let state = rows.first(where: { $0.id == id })?.state {
                        baselineState = stateName(state)
                        baselineOK = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }
                report(scenario, "baseline-observed", passed: baselineOK,
                       detail: "id=\(id) observedState=[\(baselineState)] want [any non-nil] "
                             + "waitedS=\(seconds(waited))")
                ok = ok && baselineOK

                // The 2 s cap only bounds a non-responsive engine's alert —
                // the blob is already on disk from the engine's auto-persist.
                let persisted = await vm.persistTorrentStates(resumeSaveBudget: 2)

                // ---- Check 2: persist (CROSS-INSTANCE read) ----------------------
                // A second store instance: what instance 1 wrote is what
                // instance 2 must read.
                let store2 = TorrentLibraryStore(directory: resumeDir)
                let loaded = store2.load()
                let record = loaded.first
                let blobURL = store2.resumeBlobURL(id: id)
                let blobSize = (try? blobURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1
                let persistOK = loaded.count == 1 && persisted.count == 1
                    && record?.id == id
                    && record?.stopped == false
                    && record?.name == "test1"
                    && record?.source == .torrentFile(fixtureData)
                    && record.map({ normalizedSavePath($0.savePath) })
                        == normalizedSavePath(saveDir)
                    && blobSize > 0
                report(scenario, "persist", passed: persistOK,
                       detail: "id=\(id) recordsLoaded=\(loaded.count) want 1 "
                             + "idMatch=\(record?.id == id) stopped=\(boolText(record?.stopped)) want false "
                             + "name=[\(record?.name ?? "<none>")] want test1 "
                             + "sourceIsFixtureBytes=\(record?.source == .torrentFile(fixtureData)) "
                             + "savePath=[\(record.map { normalizedSavePath($0.savePath) } ?? "<none>")] "
                             + "blob=[\(blobURL.lastPathComponent)] size=\(blobSize)B want >0 "
                             + "waitedS=\(seconds(waited))")
                ok = ok && persistOK

                // ---- Check 3: legacy-paused library simulation -------------------
                // The Pause FEATURE is removed: a `.paused` record can now
                // only arrive from a library an OLDER build wrote. Write
                // exactly that legacy shape (paused && !autoManaged, not
                // stopped) and prove a THIRD store instance reads it back.
                var legacyOK = false
                if var legacyRecord = record {
                    legacyRecord.paused = true
                    legacyRecord.autoManaged = false
                    legacyRecord.forceStarted = false
                    store2.save([legacyRecord])
                    let reread = TorrentLibraryStore(directory: resumeDir)
                        .load().first
                    legacyOK = reread?.id == id
                        && reread?.paused == true
                        && reread?.autoManaged == false
                        && reread?.stopped == false
                }
                report(scenario, "legacy-paused-written", passed: legacyOK,
                       detail: "id=\(id) cross-instance reread of the simulated "
                             + "legacy record: want paused=true autoManaged=false "
                             + "stopped=false, got passed=\(boolText(legacyOK))")
                ok = ok && legacyOK

                await engine1.stop()

                // ---- Session 2: FRESH engine, restore-paused, START, then STOP ----
                let engine2 = LibTorrentEngine()
                try await engine2.start(settings: SessionSettings(
                    savePath: saveDir, resumeDirectory: resumeDir))
                let vm2 = await TorrentListViewModel(
                    engine: engine2, savePathProvider: { saveDir }, libraryStore: store2)
                await vm2.attach()

                let restoredCount = await vm2.restoreLibrary()
                let rowsAtRestore = await vm2.rows
                let rowBack = rowsAtRestore.contains { $0.id == id }

                // The restored torrent must settle on .paused (its
                // persisted state) — deterministic, no peers required.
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

                // ---- Check: start-from-legacy-paused -----------------------------
                // The removed Pause feature's own bug was a paused torrent
                // that would not restart. Start on a restored legacy-paused
                // row takes the IN-ENGINE path: resume(). The row must LEAVE
                // .paused and the record must read running.
                try await vm2.start(id: id)
                var startOK = false
                var startedState = "nil"
                waited = 0
                while waited < 2.0 {
                    await vm2.refreshStatuses()
                    let rows = await vm2.rows
                    if let state = rows.first(where: { $0.id == id })?.state {
                        startedState = stateName(state)
                        if state != .paused { startOK = true; break }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }
                let storeStarted = TorrentLibraryStore(directory: resumeDir)
                let startedRecord = storeStarted.load().first
                let startCheckOK = startOK
                    && startedRecord?.paused == false
                    && startedRecord?.stopped == false
                report(scenario, "start-from-legacy-paused", passed: startCheckOK,
                       detail: "id=\(id) stateAfterStart=[\(startedState)] want [any non-paused] "
                             + "recordPaused=\(boolText(startedRecord?.paused)) want false "
                             + "recordStopped=\(boolText(startedRecord?.stopped)) want false "
                             + "waitedS=\(seconds(waited))")
                ok = ok && startCheckOK

                // Stop reads .stopped ACROSS a refresh pass (the stopped-row
                // guards: the torrent is gone from the engine, so a generic
                // pass would drop the row). File-keeping proof: the after-set
                // of saveDir contents must be a superset of the pre-stop
                // snapshot. The pre-written fixture file guarantees the
                // subset check a member even when the torrent allocated no
                // files — over an empty dir the check would be vacuous.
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
                // fileExists, NOT set membership: the enumerator hands back
                // symlink-resolved paths (/private/var/...) while
                // keepFile.path is the raw form, and no path API resolves
                // the leading symlink here — membership would compare two
                // spellings of the same path.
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

                // Not a reported check (pinned by XCTest). On a stopped row
                // the engine call is skipped — a throw there fails the
                // scenario via the catch.
                try await vm3.remove(id: id, deleteFiles: false)

                await engine3.stop()
                try? FileManager.default.removeItem(at: baseDir)
            } catch {
                report(scenario, "execution", passed: false, detail: "error: \(error)")
                ok = false
            }
            outcome.value = ok
        }

        if !waitForMainActorFlag(scenarioFinished, timeout: 15) {
            report(scenario, "execution", passed: false,
                   detail: "scenario did not finish within 15s")
        }
        return outcome.value
    }

}

