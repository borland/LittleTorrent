import Foundation

// appenvScenario, viewmodelScenario, uistateScenario, savepathScenario —
// new scenarios of this functionality go here, and get registered in
// SelfTest.swift's registry.

extension SelfTest {
    /// `appenv` (piece 3a): the composition root resolves the app's
    /// directories and drives the engine lifecycle through its
    /// settings-construction path.
    ///  1. `downloads-dir` — resolution returns a non-nil URL whose
    ///     lastPathComponent is "Downloads" (path printed). Resolving the
    ///     URL does not touch the folder's contents, so this is prompt-free.
    ///  2. `resume-dir` — the resolved resume directory lives under
    ///     Application Support and ends in "LittleTorrent" (path printed).
    ///     Resolved with createIfAbsent: false — no filesystem side effect,
    ///     the suite never creates or uses the real directory.
    ///  3. `lifecycle` — start+stop through AppEnvironment's
    ///     settings-construction path with TEMP save/resume dirs (the
    ///     environment's resumeDirectory is injected as the temp dir, so
    ///     the real ones are untouched). The post-stop assertion proves the
    ///     directories really flowed through: stop() persisted
    ///     session-state.dat (name from LibTorrentEngine.sessionStateFileName,
    ///     the single source of truth, as in the resume scenario) INTO THE
    ///     TEMP resume dir with size > 0 — a settings-construction that
    ///     ignored the directories cannot pass. No @MainActor delivery is
    ///     asserted here, so the DispatchSemaphore bridge is used, as in
    ///     session/addremove/status.
    static func appenvScenario(_ scenario: String) -> Bool {
        // ---- (1) downloads-dir --------------------------------------------------
        var downloadsOK = false
        if let downloads = AppEnvironment.resolveDownloadsDirectory() {
            downloadsOK = downloads.lastPathComponent == "Downloads"
            report(scenario, "downloads-dir", passed: downloadsOK,
                   detail: "lastPathComponent=\(downloads.lastPathComponent) path=\(downloads.path)")
        } else {
            report(scenario, "downloads-dir", passed: false,
                   detail: "FileManager returned no downloadsDirectory URL")
        }

        // ---- (2) resume-dir -----------------------------------------------------
        var resumeOK = false
        do {
            let resume = try AppEnvironment.resolveResumeDirectory(createIfAbsent: false)
            resumeOK = resume.lastPathComponent == "LittleTorrent"
                && resume.path.contains("/Application Support/")
            report(scenario, "resume-dir", passed: resumeOK,
                   detail: "path=\(resume.path)")
        } catch {
            report(scenario, "resume-dir", passed: false, detail: "error: \(error)")
        }

        // ---- (3) lifecycle ------------------------------------------------------
        let tempSave = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-appenv-save-\(UUID().uuidString)", isDirectory: true)
        let tempResume = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-appenv-resume-\(UUID().uuidString)", isDirectory: true)

        let env: AppEnvironment
        do {
            // Injected resume dir: the environment's settings-construction path
            // uses it, so the real Application Support directory is never used.
            env = try AppEnvironment(resumeDirectory: tempResume)
        } catch {
            report(scenario, "lifecycle", passed: false,
                   detail: "AppEnvironment init threw: \(error)")
            return downloadsOK && resumeOK
        }

        let lifecycleOK = SyncFlag()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            defer { semaphore.signal() }
            do {
                try FileManager.default.createDirectory(at: tempSave, withIntermediateDirectories: true)
                try await env.startSession(savePath: tempSave)
                await env.stopSession()
                // The session ran on the temp dirs: stop() persists session
                // state into the resume directory it was started with.
                let stateURL = tempResume.appendingPathComponent(
                    LibTorrentEngine.sessionStateFileName)
                let stateData = (try? Data(contentsOf: stateURL)) ?? Data()
                if stateData.count > 0 {
                    lifecycleOK.value = true
                } else {
                    report(scenario, "lifecycle", passed: false,
                           detail: "\(LibTorrentEngine.sessionStateFileName) missing or empty "
                                 + "in \(tempResume.path) — settings did not flow through "
                                 + "AppEnvironment.makeSettings")
                }
            } catch {
                report(scenario, "lifecycle", passed: false, detail: "error: \(error)")
            }
        }
        semaphore.wait()
        if lifecycleOK.value {
            report(scenario, "lifecycle", passed: true,
                   detail: "start+stop ok via AppEnvironment "
                         + "(savePath: \(tempSave.path), "
                         + "resumeDirectory: \(tempResume.path), "
                         + "session-state bytes>0 in temp resume dir)")
        }

        return downloadsOK && resumeOK && lifecycleOK.value
    }

    /// `viewmodel` (piece 3b): the torrent-list view model drives add,
    /// remove, and the refresh pass through the REAL engine
    /// (LibTorrentEngine, temp save/resume dirs — nothing touches the real
    /// Downloads or Application Support directories).
    ///
    /// Checks:
    ///  1. `add-failure-no-row` — garbage data must throw and create NO row
    ///     (guards the vacuity where a row is created before the add
    ///     succeeds).
    ///  2. `file-add-row` — test1.torrent added via the view model: the row
    ///     exists immediately, and a bounded-poll `refreshStatuses()` fills
    ///     the raw facts — name "test1" (proving the refresh actually
    ///     fetched something; a refresh that swallows everything can never
    ///     populate the name), progress exactly 0.0.
    ///  3. `remove-row` — the row is asserted to EXIST before the remove
    ///     ("row gone" is vacuous if the row was never there); after
    ///     `remove(id:, deleteFiles: false)` the row is gone and the
    ///     session's `torrents()` is empty.
    ///  4. `event-wakeup` — multifile.torrent ("identical") is added with NO
    ///     manual refresh: the engine's `torrentAdded` event (always posted,
    ///     2f) must wake the view model into a refresh that populates the
    ///     row. Proves the event wiring, not just the actions.
    ///  5. `magnet-row` — alpine magnet add-only smoke per the real-torrent
    ///     caveat: the row exists immediately with an empty name (the
    ///     metadata-less case is handled — a refresh pass over it neither
    ///     crashes nor drops the row), and the remove works. NOTHING is
    ///     asserted about peers, metadata arrival, or progress.
    ///
    /// Threading: this scenario drives @MainActor view-model code AND
    /// asserts @MainActor event delivery, so the main thread must stay
    /// pumpable — the `waitForMainActorFlag` pattern (2f), NOT
    /// DispatchSemaphore. The 15 s bound stays under the 20 s watchdog.
    static func viewmodelScenario(_ scenario: String) -> Bool {
        let expectedMagnetID = "f6a86eee64d65f3f970f22f64e584dfbf3a76d84"
        let alpineMagnet = "magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84&dn=alpine-standard-3.24.1-x86_64.iso"

        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fileFixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("test1.torrent")
        let multiFixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("multifile.torrent")

        let engine = LibTorrentEngine()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-viewmodel-\(UUID().uuidString)", isDirectory: true)

        let scenarioFinished = SyncFlag()
        let outcome = SyncFlag()

        Task {
            defer { scenarioFinished.value = true }
            var ok = true
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let settings = SessionSettings(savePath: tempDir, resumeDirectory: tempDir)
                try await engine.start(settings: settings)

                // The driving Task is NOT main-actor isolated (it runs on the
                // cooperative pool while the main thread pumps the run loop),
                // so every view-model access — including the isolated init —
                // is awaited across the main-actor boundary.
                let vm = await TorrentListViewModel(engine: engine, savePath: tempDir)
                await vm.attach()

                // ---- (1) add-failure-no-row --------------------------------------
                do {
                    _ = try await vm.add(torrentData: Data("definitely-not-a-torrent-file".utf8))
                    let rowsAfterBadAdd = await vm.rows
                    report(scenario, "add-failure-no-row", passed: false,
                           detail: "invalid add did NOT throw; rows=\(rowsAfterBadAdd.count)")
                    ok = false
                } catch {
                    let rowsAfter = await vm.rows
                    let noRowOK = rowsAfter.isEmpty
                    report(scenario, "add-failure-no-row", passed: noRowOK,
                           detail: "threw=\(type(of: error)) "
                                 + "rowsAfterFailedAdd=\(rowsAfter.count) expected=0")
                    ok = ok && noRowOK
                }

                // ---- (2) file-add-row ---------------------------------------------
                let torrentData = try Data(contentsOf: fileFixtureURL)
                let fileID = try await vm.add(torrentData: torrentData)
                let rowsAtAdd = await vm.rows
                let rowExists = rowsAtAdd.contains { $0.id == fileID }

                // Bounded-poll the MANUAL refresh pass: the raw facts must come
                // from the refresh, so a refresh that swallows every error or
                // never reads status can never populate the name.
                var nameOK = false
                var progressOK = false
                var lastRow: TorrentRow?
                var waited = 0.0
                while waited < 5 {
                    await vm.refreshStatuses()
                    let rowsNow = await vm.rows
                    if let row = rowsNow.first(where: { $0.id == fileID }) {
                        lastRow = row
                        nameOK = row.name == "test1"
                        progressOK = row.progress == 0.0
                        if nameOK && progressOK { break }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }
                let fileOK = rowExists && nameOK && progressOK
                let rowState = lastRow?.state.map(stateName) ?? "nil"
                let rowProgress = lastRow.map { String($0.progress) } ?? "<none>"
                report(scenario, "file-add-row", passed: fileOK,
                       detail: "id=\(fileID) rowExists=\(rowExists) "
                             + "name=\(lastRow?.name ?? "<none>") expected=test1 "
                             + "progress=\(rowProgress) expected=0.0 state=\(rowState) "
                             + "waitedS=\(seconds(waited))")
                ok = ok && fileOK

                // ---- (3) remove-row ------------------------------------------------
                // The row must exist BEFORE the remove, or "row gone" proves
                // nothing.
                let rowsBefore = await vm.rows
                let rowBeforeRemove = rowsBefore.contains { $0.id == fileID }
                try await vm.remove(id: fileID, deleteFiles: false)
                let rowsAfter = await vm.rows
                let rowAfterRemove = rowsAfter.contains { $0.id == fileID }
                let sessionCount = await engine.torrents().count
                let removeOK = rowBeforeRemove && !rowAfterRemove && sessionCount == 0
                report(scenario, "remove-row", passed: removeOK,
                       detail: "id=\(fileID) rowBefore=\(rowBeforeRemove) expected=true "
                             + "rowAfter=\(rowAfterRemove) expected=false "
                             + "sessionTorrents=\(sessionCount) expected=0 "
                             + "rowsLeft=\(rowsAfter.count)")
                ok = ok && removeOK

                // ---- (4) event-wakeup ----------------------------------------------
                // NO manual refresh after this add: the torrentAdded event
                // (always posted at add time, 2f) must wake the view model
                // into a refresh that populates the row from real status.
                let multiData = try Data(contentsOf: multiFixtureURL)
                let multiID = try await vm.add(torrentData: multiData)
                var wakeupName = ""
                var wakeupOK = false
                var waited2 = 0.0
                while waited2 < 10 {
                    let rowsNow = await vm.rows
                    if let row = rowsNow.first(where: { $0.id == multiID }), !row.name.isEmpty {
                        wakeupName = row.name
                        wakeupOK = row.name == "identical"
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited2 += 0.1
                }
                // Cleanup through the view model.
                try await vm.remove(id: multiID, deleteFiles: false)
                report(scenario, "event-wakeup", passed: wakeupOK,
                       detail: "id=\(multiID) name=\(wakeupName.isEmpty ? "<empty>" : wakeupName) "
                             + "expected=identical (populated by event wake-up, no manual "
                             + "refresh) waitedS=\(seconds(waited2))")
                ok = ok && wakeupOK

                // ---- (5) magnet-row --------------------------------------------------
                // Add-only smoke per the real-torrent caveat: assert the row
                // exists immediately with an empty name, that a refresh pass
                // over the metadata-less torrent neither crashes nor drops
                // the row, and that the remove works. Assert NOTHING about
                // peers, metadata arrival, or progress (nameAfterRefresh is
                // printed as evidence, not asserted).
                let magnetID = try await vm.addMagnet(link: alpineMagnet)
                let rowsAtMagnetAdd = await vm.rows
                let magnetRowExists = rowsAtMagnetAdd.contains { $0.id == magnetID }
                let magnetNameEmpty = rowsAtMagnetAdd.first(where: { $0.id == magnetID })?.name.isEmpty ?? false
                await vm.refreshStatuses()
                let rowsAfterMagnetRefresh = await vm.rows
                let magnetRowSurvives = rowsAfterMagnetRefresh.contains { $0.id == magnetID }
                let magnetNameAfter = rowsAfterMagnetRefresh.first(where: { $0.id == magnetID })?.name ?? "<gone>"
                try await vm.remove(id: magnetID, deleteFiles: false)
                let rowsFinal = await vm.rows
                let magnetGone = !rowsFinal.contains { $0.id == magnetID }
                let magnetOK = magnetRowExists && magnetNameEmpty
                    && magnetRowSurvives && magnetGone
                report(scenario, "magnet-row", passed: magnetOK,
                       detail: "id=\(magnetID) expectedID=\(expectedMagnetID) "
                             + "idMatches=\(magnetID.lowercased() == expectedMagnetID) "
                             + "rowExists=\(magnetRowExists) nameEmptyAtAdd=\(magnetNameEmpty) "
                             + "survivesRefresh=\(magnetRowSurvives) "
                             + "nameAfterRefresh=[\(magnetNameAfter)] "
                             + "rowGoneAfterRemove=\(magnetGone)")
                ok = ok && magnetOK

                await engine.stop()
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

    /// `uistate` (piece 3c): row presentation + start/stop semantics,
    /// verified headlessly against the real LibTorrentEngine with temp dirs.
    ///
    /// 2026-12-24 (XCTest migration task): the scenario's `formatters`
    /// check — pure RowPresentation unit checks with NO engine involvement
    /// — moved to XCTest (`app/Tests/RowPresentationTests.swift`, which
    /// covers every value it asserted: the three decided progressText
    /// strings incl. the non-trivial 0.4242 probe, the displayName
    /// fallback, all nine stateLabels, the row-extension wiring at 0.4242,
    /// and decision 7's `.queued` enablement). What remains here is
    /// engine-driven: the fresh-row nil-state enablement and the observed
    /// progressText bound to a REAL refreshed row, and the start/stop
    /// semantics through the real engine.
    ///
    /// Checks:
    ///  1. `progress-text` — the fresh row (state `nil`) has NO enablement
    ///     (startEnabled/stopEnabled both false: nil means "not enabled yet",
    ///     NOT "paused" — 3b's raw-fact note). After a bounded-poll refresh
    ///     OBSERVES a state, the row's progressText == "0.0%" (printed). The
    ///     assertion binds to the observed row, not the fresh one — a
    ///     formatter checked against the initial 0.0 would pass without any
    ///     refresh at all.
    ///  2. `stop-paused` — baseline first: the observed state must NOT be
    ///     `.paused`, or "stop -> .paused" would be a no-op on an already
    ///     paused torrent (a fresh torrent reads `.queued`: paused &&
    ///     autoManaged — never `.paused`). Then `stop(id)`
    ///     (setAutoManage(false)+pause, in that order — the 2i pattern) ->
    ///     bounded poll -> state `.paused`, startEnabled true, stopEnabled
    ///     false (BOTH directions asserted, so a hardcoded-enablement
    ///     mutation cannot pass).
    ///  3. `start-active` — `start(id)` (resume; auto-manage is already
    ///     cleared by stop, so per 2i the queue manager cannot interfere and
    ///     the resume is deterministic) -> bounded poll -> `state.isActive`
    ///     — asserting isActive, NOT a specific state (the default_flags
    ///     window burned 2f/2i: .downloading/.queued/.checking are all
    ///     acceptable); enablement flips (startEnabled false, stopEnabled
    ///     true — the other direction of both).
    ///  4. `polling-smoke` — startPolling()/stopPolling() execute and the
    ///     list survives a 1.5 s pump window with the timer running.
    ///     CRASH-SAFETY ONLY: the timer is GUI-only sugar (spec), so its
    ///     timing is deliberately NOT asserted — a mutation that never
    ///     starts the timer cannot fail this check (documented, not hidden).
    ///  5. `unknown-id-throws` — (piece 3f, folding in 3c's gate)
    ///     `start(id)`/`stop(id)` with a `TorrentID` the session does not
    ///     know must throw `TorrentListError.unknownTorrent` carrying that
    ///     same id. The view model's guard (TorrentListViewModel.swift:161,
    ///     :183) fires before any engine operation, so the check is
    ///     deterministic and network-independent — no polling, and the
    ///     timing budget below is unchanged.
    ///
    /// Threading: the `waitForMainActorFlag` pattern (2f) — the driving Task
    /// runs on the cooperative pool while the main thread pumps the run
    /// loop, so @MainActor view-model work and engine event delivery both
    /// run. Timing budget, RE-CHECKED per 3b's margin warning (its 5+10 s
    /// was tight against the 15 s bound): bounded polls 3+3+3 s + 1.5 s
    /// smoke = 10.5 s worst case, plus engine start/stop — under the 15 s
    /// scenario timeout and the 20 s watchdog.
    static func uistateScenario(_ scenario: String) -> Bool {
        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fileFixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("test1.torrent")

        let engine = LibTorrentEngine()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-uistate-\(UUID().uuidString)", isDirectory: true)

        let scenarioFinished = SyncFlag()
        let outcome = SyncFlag()

        Task {
            defer { scenarioFinished.value = true }
            var ok = true
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let settings = SessionSettings(savePath: tempDir, resumeDirectory: tempDir)
                try await engine.start(settings: settings)

                // The driving Task is NOT main-actor isolated (it runs on the
                // cooperative pool while the main thread pumps the run loop),
                // so every view-model access — including the isolated init —
                // is awaited across the main-actor boundary.
                let vm = await TorrentListViewModel(engine: engine, savePath: tempDir)
                await vm.attach()

                // ---- (1) add fixture + progress-text ----------------------------
                let torrentData = try Data(contentsOf: fileFixtureURL)
                let id = try await vm.add(torrentData: torrentData)

                // Fresh row: state nil -> NO enablement yet. The nil-as-paused
                // misreading would wrongly enable Start here; the assertion
                // pins "not paused, not active" -> both false.
                let rowsAtAdd = await vm.rows
                let freshRow = rowsAtAdd.first(where: { $0.id == id })
                let freshStateNil = freshRow?.state == nil
                let freshStartEnabled = freshRow?.startEnabled ?? true
                let freshStopEnabled = freshRow?.stopEnabled ?? true
                let freshNotEnabled = !freshStartEnabled && !freshStopEnabled

                // Bounded poll until the refresh pass OBSERVES a state (the
                // row starts nil). Name/progress fill in the same pass.
                var observedRow: TorrentRow?
                var waited = 0.0
                while waited < 3 {
                    await vm.refreshStatuses()
                    let rowsNow = await vm.rows
                    if let row = rowsNow.first(where: { $0.id == id }), row.state != nil {
                        observedRow = row
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }
                let observedProgressOK = observedRow?.progress == 0.0
                let observedTextOK = observedRow?.progressText == "0.0%"
                let progressOK = freshStateNil && freshNotEnabled
                    && observedRow != nil && observedProgressOK && observedTextOK
                let observedStateName = observedRow?.state.map(stateName) ?? "nil"
                let observedProgressText = observedRow?.progressText ?? "<none>"
                let observedName = observedRow?.name ?? "<none>"
                let observedProgress = observedRow.map { String($0.progress) } ?? "<none>"
                report(scenario, "progress-text", passed: progressOK,
                       detail: "id=\(id) fresh: stateNil=\(freshStateNil) "
                             + "startEnabled=\(freshStartEnabled) stopEnabled=\(freshStopEnabled) "
                             + "want false/false | observed: state=\(observedStateName) "
                             + "name=[\(observedName)] progress=\(observedProgress) "
                             + "progressText=[\(observedTextOK ? "0.0%" : observedProgressText)] "
                             + "want 0.0% waitedS=\(seconds(waited))")
                ok = ok && progressOK

                // ---- (2) stop-paused ---------------------------------------------
                // Baseline first: the state right before stop must NOT be
                // `.paused`, or the check below would be vacuous. A fresh
                // torrent reads `.queued` (paused && autoManaged — default_flags,
                // 2f) and can never read `.paused` while auto-managed, so this
                // baseline is deterministic.
                let rowsBeforeStop = await vm.rows
                let preStopState = rowsBeforeStop.first(where: { $0.id == id })
                    .flatMap { $0.state }
                let baselineNotPaused = preStopState != nil && preStopState != .paused
                let baselineName = preStopState.map(stateName) ?? "nil"

                try await vm.stop(id: id)
                var stoppedRow: TorrentRow?
                var stoppedStartEnabled: Bool?
                var stoppedStopEnabled: Bool?
                // Last row observed while polling, regardless of the
                // predicate — so a FAIL line shows what was ACTUALLY seen
                // (2i's pollStatus principle) rather than just "no".
                var lastStoppedObserved: TorrentRow?
                var waited2 = 0.0
                while waited2 < 3 {
                    await vm.refreshStatuses()
                    let rowsNow = await vm.rows
                    if let row = rowsNow.first(where: { $0.id == id }) {
                        lastStoppedObserved = row
                        if row.state == .paused {
                            stoppedRow = row
                            stoppedStartEnabled = row.startEnabled
                            stoppedStopEnabled = row.stopEnabled
                            break
                        }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited2 += 0.1
                }
                let stoppedStateOK = stoppedRow?.state == .paused
                let stopOK = baselineNotPaused && stoppedStateOK
                    && stoppedStartEnabled == true && stoppedStopEnabled == false
                let stoppedShown = stoppedRow ?? lastStoppedObserved
                let stoppedStateName = stoppedShown?.state.map(stateName) ?? "nil"
                let stoppedStartText = boolText(stoppedStartEnabled)
                let stoppedStopText = boolText(stoppedStopEnabled)
                report(scenario, "stop-paused", passed: stopOK,
                       detail: "id=\(id) baselineState=\(baselineName) (must not be paused) "
                             + "afterStop: state=\(stoppedStateName) want paused "
                             + "startEnabled=\(stoppedStartText) want true "
                             + "stopEnabled=\(stoppedStopText) want false "
                             + "waitedS=\(seconds(waited2))")
                ok = ok && stopOK

                // ---- (3) start-active ---------------------------------------------
                // After stop, auto-manage is cleared, so resume() is
                // deterministic (2i: the queue manager only acts on
                // auto-managed torrents). Assert isActive, NOT a specific
                // state — the default_flags window burned 2f/2i.
                try await vm.start(id: id)
                var activeRow: TorrentRow?
                var activeStartEnabled: Bool?
                var activeStopEnabled: Bool?
                // Last row observed while polling, regardless of the
                // predicate — so a FAIL line shows what was ACTUALLY seen
                // (2i's pollStatus principle) rather than just "no".
                var lastActiveObserved: TorrentRow?
                var waited3 = 0.0
                while waited3 < 3 {
                    await vm.refreshStatuses()
                    let rowsNow = await vm.rows
                    if let row = rowsNow.first(where: { $0.id == id }) {
                        lastActiveObserved = row
                        if row.state?.isActive == true {
                            activeRow = row
                            activeStartEnabled = row.startEnabled
                            activeStopEnabled = row.stopEnabled
                            break
                        }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited3 += 0.1
                }
                let activeShown = activeRow ?? lastActiveObserved
                let activeState = activeShown.flatMap { $0.state }
                let startOK = activeState?.isActive == true
                    && activeStartEnabled == false && activeStopEnabled == true
                let activeStateName = activeState.map(stateName) ?? "nil"
                let activeStartText = boolText(activeStartEnabled)
                let activeStopText = boolText(activeStopEnabled)
                let activeIsActiveText = boolText(activeState?.isActive)
                report(scenario, "start-active", passed: startOK,
                       detail: "id=\(id) afterStart: state=\(activeStateName) "
                             + "isActive=\(activeIsActiveText) want true "
                             + "startEnabled=\(activeStartText) want false "
                             + "stopEnabled=\(activeStopText) want true "
                             + "waitedS=\(seconds(waited3))")
                ok = ok && startOK

                // ---- (4) polling-smoke -------------------------------------------
                // startPolling()/stopPolling() execute; the list survives a
                // 1.5 s pump window with the timer running. Crash-safety
                // only — timer timing is GUI-only sugar and is deliberately
                // not asserted (spec).
                await vm.startPolling()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await vm.stopPolling()
                let rowsAfterSmoke = await vm.rows
                let smokePresent = rowsAfterSmoke.contains { $0.id == id }
                let smokeOK = rowsAfterSmoke.count == 1 && smokePresent
                report(scenario, "polling-smoke", passed: smokeOK,
                       detail: "rowsAfterSmoke=\(rowsAfterSmoke.count) expected=1 "
                             + "idPresent=\(smokePresent) expected=true "
                             + "(crash-safety only; timer timing not asserted per spec)")
                ok = ok && smokeOK

                // ---- (5) unknown-id-throws -------------------------------------------
                // Piece 3f, folding in 3c's implemented-but-untested gate:
                // start/stop with a TorrentID the session does not know must
                // throw TorrentListError.unknownTorrent carrying that same id
                // (the view model never names the engine's error type). Each
                // call owns its own do/catch (2h's lesson) so a wrong error
                // type or a silent no-return is reported distinctly instead
                // of falling into the scenario's outer catch. The bogus id is
                // absent from the session by construction — no polling, no
                // timing budget change.
                let bogusID: TorrentID = "0123456789abcdef0123456789abcdef01234567"
                var startThrewUnknown = false
                var stopThrewUnknown = false
                var startOutcome = "did not throw (silent no-op)"
                var stopOutcome = "did not throw (silent no-op)"
                do {
                    try await vm.start(id: bogusID)
                } catch let error as TorrentListError {
                    if case .unknownTorrent(let threwID) = error, threwID == bogusID {
                        startThrewUnknown = true
                        startOutcome = "threw unknownTorrent, id matches"
                    } else {
                        startOutcome = "wrong TorrentListError case: \(error)"
                    }
                } catch {
                    startOutcome = "wrong error type: \(error)"
                }
                do {
                    try await vm.stop(id: bogusID)
                } catch let error as TorrentListError {
                    if case .unknownTorrent(let threwID) = error, threwID == bogusID {
                        stopThrewUnknown = true
                        stopOutcome = "threw unknownTorrent, id matches"
                    } else {
                        stopOutcome = "wrong TorrentListError case: \(error)"
                    }
                } catch {
                    stopOutcome = "wrong error type: \(error)"
                }
                let unknownIDOK = startThrewUnknown && stopThrewUnknown
                report(scenario, "unknown-id-throws", passed: unknownIDOK,
                       detail: "bogusID=\(bogusID) "
                             + "startThrewUnknown=\(boolText(startThrewUnknown)) [\(startOutcome)] "
                             + "stopThrewUnknown=\(boolText(stopThrewUnknown)) [\(stopOutcome)]")
                ok = ok && unknownIDOK

                // Cleanup: drop the row through the view model, stop the engine.
                try await vm.remove(id: id, deleteFiles: false)
                await engine.stop()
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

    /// `savepath` (piece 5b): the save-path provider + the explicit per-add
    /// override, proven against the REAL LibTorrentEngine with temp dirs.
    ///
    /// F6: assertions go through `TorrentStatus.savePath` — the status echo
    /// of the add-time `TorrentAddOptions.savePath` — NEVER by waiting for
    /// files on disk: a paused/queued torrent never touches disk (3d), so a
    /// disk-waiting scenario would hang to the watchdog or pass vacuously.
    ///
    /// Checks:
    ///  1. `provider-dir-a` — the provider is backed by a mutable box →
    ///     dirA; add test1.torrent through the view model; bounded poll:
    ///     status().savePath == dirA (path printed).
    ///  2. `provider-live-dir-b` — flip the box to dirB; add
    ///     multifile.torrent; status().savePath == dirB. Proves the provider
    ///     is evaluated AT ADD TIME, not cached at init (5b mutation M1
    ///     targets this check).
    ///  3. `explicit-override-dir-c` — REMOVE the test1 torrent FIRST
    ///     (remove-first rule: info-hash ids are deterministic — never
    ///     re-add a live torrent), then re-add with an explicit `savePath:`
    ///     override of dirC while the provider still reads dirB → dirC wins
    ///     over the provider (5b mutation M2 targets this check).
    ///
    /// Timing: status facts exist immediately after add (F6). Each check's
    /// bounded poll is capped at 2.5 s — three checks, ≤ 7.5 s worst case,
    /// well under the 15 s pump bound and the 20 s watchdog (4a's ceiling
    /// lesson). Threading: the `waitForMainActorFlag` pattern (2f), never
    /// DispatchSemaphore.
    static func savepathScenario(_ scenario: String) -> Bool {
        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fileFixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("test1.torrent")
        let multiFixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("multifile.torrent")

        let engine = LibTorrentEngine()
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-savepath-\(UUID().uuidString)", isDirectory: true)
        let dirA = baseDir.appendingPathComponent("a", isDirectory: true)
        let dirB = baseDir.appendingPathComponent("b", isDirectory: true)
        let dirC = baseDir.appendingPathComponent("c", isDirectory: true)

        let scenarioFinished = SyncFlag()
        let outcome = SyncFlag()

        Task {
            defer { scenarioFinished.value = true }
            var ok = true
            do {
                try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
                for dir in [dirA, dirB, dirC] {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                }
                // The session-level default save path is the temp base dir;
                // the per-add options (provider / explicit override) are what
                // is under test — all three asserted dirs are DISTINCT
                // subdirectories, so the session default can never satisfy an
                // assertion by accident.
                let settings = SessionSettings(savePath: baseDir, resumeDirectory: baseDir)
                try await engine.start(settings: settings)

                // The provider is backed by a mutable, lock-guarded box: the
                // driving Task flips it between adds (off the main actor)
                // while the @MainActor provider closure reads it at add time.
                let dirBox = SaveDirBox(dirA)
                let vm = await TorrentListViewModel(
                    engine: engine, savePathProvider: { dirBox.value })
                await vm.attach()

                let fileData = try Data(contentsOf: fileFixtureURL)
                let multiData = try Data(contentsOf: multiFixtureURL)

                // ---- (1) provider-dir-a -------------------------------------------
                let idA = try await vm.add(torrentData: fileData)
                let a = await pollSavePath(engine: engine, id: idA, expected: dirA)
                report(scenario, "provider-dir-a", passed: a.matched,
                       detail: "id=\(idA) observedSavePath=[\(a.observed)] "
                             + "expected=[\(a.expected)] waitedS=\(seconds(a.waited))")
                ok = ok && a.matched

                // ---- (2) provider-live-dir-b --------------------------------------
                dirBox.value = dirB
                let idB = try await vm.add(torrentData: multiData)
                let b = await pollSavePath(engine: engine, id: idB, expected: dirB)
                report(scenario, "provider-live-dir-b", passed: b.matched,
                       detail: "id=\(idB) observedSavePath=[\(b.observed)] "
                             + "expected=[\(b.expected)] (provider flipped dirA->dirB "
                             + "after the first add; a provider cached at init would "
                             + "still read dirA) waitedS=\(seconds(b.waited))")
                ok = ok && b.matched

                // ---- (3) explicit-override-dir-c ----------------------------------
                // Remove-first: the info-hash id is deterministic, so the
                // torrent must be OUT of the session before it is re-added.
                try await vm.remove(id: idA, deleteFiles: false)
                let providerStillAt = normalizedSavePath(dirBox.value)
                let idC = try await vm.add(torrentData: fileData, savePath: dirC)
                let c = await pollSavePath(engine: engine, id: idC, expected: dirC)
                report(scenario, "explicit-override-dir-c", passed: c.matched,
                       detail: "id=\(idC) observedSavePath=[\(c.observed)] "
                             + "expected=[\(c.expected)] providerStillAt=[\(providerStillAt)] "
                             + "(the explicit override must win over the provider) "
                             + "waitedS=\(seconds(c.waited))")
                ok = ok && c.matched

                // Cleanup through the view model; stop the engine.
                try await vm.remove(id: idB, deleteFiles: false)
                try await vm.remove(id: idC, deleteFiles: false)
                await engine.stop()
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
    ///     poll with a non-paused baseline first, the uistate pattern),
    ///     then `persistTorrentStates()`. Asserted through a SECOND store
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
    ///  3. `remove-clears-library` — removing the restored torrent through
    ///     the view model empties BOTH the session and the persisted
    ///     library (the list is the authority — TorrentLibraryStore.remove).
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

                // Baseline first (the uistate pattern): the state before
                // Stop must NOT already be .paused, or the whole scenario
                // would prove nothing about the stop->persist->restore chain.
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

                // ---- Check 3: remove clears the persisted library -----------------
                let rowsBeforeRemove = await vm2.rows
                let removeBaseline = rowsBeforeRemove.contains { $0.id == id }
                try await vm2.remove(id: id, deleteFiles: false)
                let sessionAfterRemove = await engine2.torrents().count
                let libraryAfterRemove = store2.load()
                let removeOK = removeBaseline && sessionAfterRemove == 0
                    && libraryAfterRemove.isEmpty
                report(scenario, "remove-clears-library", passed: removeOK,
                       detail: "id=\(id) rowBeforeRemove=\(removeBaseline) expected=true "
                             + "sessionTorrents=\(sessionAfterRemove) want 0 "
                             + "libraryRecords=\(libraryAfterRemove.count) want 0")
                ok = ok && removeOK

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

    /// One bounded-poll save-path check: polls the torrent's status until
    /// `TorrentStatus.savePath` equals `expected` (normalized on BOTH sides —
    /// see `normalizedSavePath`), or the 2.5 s bound expires. The bound is
    /// the 5b budget (≤ 3 × 2.5 s across the three checks); status facts
    /// exist immediately after add (F6), so the real wait is ~0.1 s. Returns
    /// the LAST observed raw path so a FAIL line shows what was actually
    /// seen (2i's pollStatus principle) rather than just "no".
    private static func pollSavePath(
        engine: LibTorrentEngine, id: TorrentID, expected: URL,
        timeout: TimeInterval = 2.5
    ) async -> (observed: String, expected: String, matched: Bool, waited: Double) {
        let want = normalizedSavePath(expected)
        var waited = 0.0
        var last = "<no status>"
        while waited < timeout {
            if let torrent = await engine.torrent(id: id),
               let status = try? await torrent.status() {
                last = status.savePath.path
                if normalizedSavePath(status.savePath) == want {
                    return (last, want, true, waited)
                }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            waited += 0.1
        }
        return (last, want, false, waited)
    }
}

/// A mutable, lock-guarded URL box: the `savepath` scenario's provider
/// backing. The driving Task flips the value between adds (cross-thread,
/// off the main actor) while the @MainActor provider closure reads it at
/// add time. Same pattern as `SelfTest.SyncFlag` (lock-guarded, @unchecked
/// Sendable).
final class SaveDirBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: URL

    init(_ url: URL) { stored = url }

    var value: URL {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// Normalizes a save path for comparison: resolves symlinks (TMPDIR sits
/// under /var, itself a symlink to /private/var — libtorrent may echo
/// either form) and strips any trailing separator. BOTH sides of every
/// save-path assertion go through this, so the comparison is honest
/// without depending on libtorrent's path-echo quirks.
private func normalizedSavePath(_ url: URL) -> String {
    var path = url.resolvingSymlinksInPath().standardizedFileURL.path
    while path.count > 1, path.hasSuffix("/") {
        path.removeLast()
    }
    return path
}
