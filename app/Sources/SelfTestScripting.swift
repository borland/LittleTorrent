import Foundation

// scriptingScenario — new scenarios of this
// functionality go here, and get registered in SelfTest.swift's registry.

extension SelfTest {
    /// `scripting` (piece 4a): the scripting command executor drives the
    /// REAL LibTorrentEngine through the view model, headlessly, with temp
    /// dirs. The executor (ScriptingCommands.swift) is the same code the 4b
    /// AE handlers will call — this scenario proves the EXECUTOR LOGIC; it
    /// proves nothing about Apple-event delivery (that is 4b, AE-typed, and
    /// 4d, cross-process).
    ///
    /// Checks:
    ///  1. `empty-list` — a fresh session: `list` returns zero records and
    ///     `count` returns 0.
    ///  2. `add-file-list` — `add torrent file <test1.torrent path>`: the
    ///     executor's returned id finds a record after a bounded-poll
    ///     refresh with displayName "test1", progressText "0.0%", and
    ///     stateLabel "Queued" with startEnabled true / stopEnabled false
    ///     — the fresh-torrent fact (D2: default_flags = auto_managed |
    ///     paused; `.queued` is NOT active, so Start is the available
    ///     action — decision 7's enablement). NO active state is asserted.
    ///  3. `stop-paused` — `stop <id>` (the executor's stop, which routes
    ///     through vm.stop's setAutoManage(false)+pause ordering — D1):
    ///     bounded poll -> stateLabel "Paused", startEnabled true,
    ///     stopEnabled false (both directions, so a hardcoded-enablement
    ///     mutation cannot pass).
    ///  4. `start-active` — `start <id>` (auto-manage already cleared by
    ///     stop, so resume is deterministic per 2i): bounded poll ->
    ///     stopEnabled true (== state.isActive per B2 — asserting the
    ///     ACTIVE SEMANTIC, not a specific state: the default_flags window
    ///     burned 2f/2i) and startEnabled false; the stateLabel string is
    ///     printed as evidence only.
    ///  5. `remove-empty` — the row must exist BEFORE the remove, then
    ///     `remove <id>` -> the record is gone, `list` is empty, `count`
    ///     is 0, and the session's torrents() is empty.
    ///  6. `magnet-dn` — the alpine magnet: the record appears immediately
    ///     at the returned id, and a bounded-poll refresh fills
    ///     displayName with the `dn=` value WITHOUT any network (D3 — the
    ///     only network-independent name assertion allowed; NOTHING is
    ///     asserted about peers, metadata arrival, or progress) -> then
    ///     `remove <id>` empties the list.
    ///  7. `file-error` — `add torrent file <path that does not exist>`
    ///     throws ScriptingError.fileNotFound (the scripting layer's own
    ///     error; no row is created). Positive control for the error path:
    ///     a swallowed or mis-typed error fails here.
    ///  8. `unknown-id-throws` — `start`/`stop` with a bogus id throw
    ///     TorrentListError.unknownTorrent carrying that id (the view
    ///     model's guard fires before any engine op — deterministic, no
    ///     polling). Positive control that the executor surfaces the guard
    ///     rather than answering everything.
    ///
    /// Threading: the `waitForMainActorFlag` pattern (2f) — the driving
    /// Task runs on the cooperative pool while the main thread pumps the
    /// run loop, so @MainActor view-model work and engine event delivery
    /// both run. Timing budget, stated explicitly (B6 warned 3b's 5+10 s
    /// was tight): bounded polls 4 x 2.5 s = 10 s worst-case CEILING,
    /// leaving ~5 s of headroom for engine start/stop and teardown under
    /// the 15 s scenario timeout and the 20 s watchdog — the mutation
    /// runs (M1) exercised the all-ceilings-hit path and showed 4x3 s +
    /// overhead overran 15 s, which is why the ceilings are 2.5 s, not 3.
    /// Every ceiling is a fallback only: each poll breaks as soon as its
    /// predicate holds, and in practice all four resolve in well under a
    /// second (test1's metadata is local, pause/resume settle immediately,
    /// and the magnet's dn name is present at the first refresh — D3).
    static func scriptingScenario(_ scenario: String) -> Bool {
        let alpineMagnet = "magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84&dn=alpine-standard-3.24.1-x86_64.iso"
        let expectedDnName = "alpine-standard-3.24.1-x86_64.iso"

        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fileFixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("test1.torrent")

        let engine = LibTorrentEngine()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-scripting-\(UUID().uuidString)", isDirectory: true)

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
                let commands = ScriptingCommands(viewModel: vm)

                // ---- (1) empty-list ------------------------------------------------
                let recordsAtStart = await commands.list()
                let countAtStart = await commands.count()
                let emptyOK = recordsAtStart.isEmpty && countAtStart == 0
                report(scenario, "empty-list", passed: emptyOK,
                       detail: "listRecords=\(recordsAtStart.count) count=\(countAtStart) "
                             + "expected=0/0")
                ok = ok && emptyOK

                // ---- (2) add-file-list ---------------------------------------------
                let addedID = try await commands.add(torrentFileAtPath: fileFixtureURL.path)

                // Bounded-poll the refresh until the record shows the fresh
                // facts: the record must come from the view model's rows (a
                // hardcoded record can never match the engine-issued id, and
                // a stale/never-refreshed row can never fill name/progress).
                var fileRecordOK = false
                var lastFileRecord: ScriptingTorrentRecord?
                var waited = 0.0
                while waited < 2.5 {
                    await vm.refreshStatuses()
                    let records = await commands.list()
                    if let rec = records.first(where: { $0.id == addedID }) {
                        lastFileRecord = rec
                        // D2: a fresh torrent reads .queued (auto_managed|paused)
                        // -> label "Queued", Start available, Stop not (decision 7).
                        fileRecordOK = rec.displayName == "test1"
                            && rec.progressText == "0.0%"
                            && rec.stateLabel == "Queued"
                            && rec.startEnabled && !rec.stopEnabled
                        if fileRecordOK { break }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }
                let shown = lastFileRecord
                report(scenario, "add-file-list", passed: fileRecordOK,
                       detail: "id=\(addedID) "
                             + "displayName=[\(shown?.displayName ?? "<none>")] expected=[test1] "
                             + "progressText=[\(shown?.progressText ?? "<none>")] expected=[0.0%] "
                             + "stateLabel=[\(shown?.stateLabel ?? "<nil>")] expected=[Queued] "
                             + "startEnabled=\(boolText(shown?.startEnabled)) expected=true "
                             + "stopEnabled=\(boolText(shown?.stopEnabled)) expected=false "
                             + "waitedS=\(seconds(waited))")
                ok = ok && fileRecordOK

                // ---- (3) stop-paused -----------------------------------------------
                // Baseline: check (2) already pinned stateLabel "Queued"
                // (never .paused while auto-managed), so "stop -> Paused"
                // cannot be vacuous. The executor's stop routes through
                // vm.stop's setAutoManage(false)+pause ordering (D1) — this
                // check is what a bare-pause mutation fails (the torrent
                // would read .queued, not .paused; 3c-M5).
                try await commands.stop(id: addedID)
                var stoppedRecordOK = false
                var lastStoppedRecord: ScriptingTorrentRecord?
                var waited2 = 0.0
                while waited2 < 2.5 {
                    await vm.refreshStatuses()
                    let records = await commands.list()
                    if let rec = records.first(where: { $0.id == addedID }) {
                        lastStoppedRecord = rec
                        stoppedRecordOK = rec.stateLabel == "Paused"
                            && rec.startEnabled && !rec.stopEnabled
                        if stoppedRecordOK { break }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited2 += 0.1
                }
                let stoppedShown = lastStoppedRecord
                report(scenario, "stop-paused", passed: stoppedRecordOK,
                       detail: "id=\(addedID) baseline=Queued (never paused while auto-managed) "
                             + "stateLabel=[\(stoppedShown?.stateLabel ?? "<nil>")] expected=[Paused] "
                             + "startEnabled=\(boolText(stoppedShown?.startEnabled)) expected=true "
                             + "stopEnabled=\(boolText(stoppedShown?.stopEnabled)) expected=false "
                             + "waitedS=\(seconds(waited2))")
                ok = ok && stoppedRecordOK

                // ---- (4) start-active ----------------------------------------------
                // After stop, auto-manage is cleared, so resume is
                // deterministic (2i). Assert the ACTIVE SEMANTIC via
                // stopEnabled (== state.isActive per B2) and NOT a specific
                // state — the default_flags window burned 2f/2i.
                try await commands.start(id: addedID)
                var activeRecordOK = false
                var lastActiveRecord: ScriptingTorrentRecord?
                var waited3 = 0.0
                while waited3 < 2.5 {
                    await vm.refreshStatuses()
                    let records = await commands.list()
                    if let rec = records.first(where: { $0.id == addedID }) {
                        lastActiveRecord = rec
                        activeRecordOK = rec.stopEnabled && !rec.startEnabled
                        if activeRecordOK { break }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited3 += 0.1
                }
                let activeShown = lastActiveRecord
                report(scenario, "start-active", passed: activeRecordOK,
                       detail: "id=\(addedID) stopEnabled=\(boolText(activeShown?.stopEnabled)) "
                             + "expected=true (== state.isActive; specific state NOT asserted) "
                             + "startEnabled=\(boolText(activeShown?.startEnabled)) expected=false "
                             + "stateLabel=[\(activeShown?.stateLabel ?? "<nil>")] (evidence) "
                             + "waitedS=\(seconds(waited3))")
                ok = ok && activeRecordOK

                // ---- (5) remove-empty ----------------------------------------------
                // The record must exist BEFORE the remove, or "empty"
                // proves nothing.
                let recordsBeforeRemove = await commands.list()
                let recordBeforeRemove =
                    recordsBeforeRemove.contains { $0.id == addedID }
                try await commands.remove(id: addedID)
                let recordsAfterRemove = await commands.list()
                let countAfterRemove = await commands.count()
                let sessionCount = await engine.torrents().count
                let removeOK = recordBeforeRemove && recordsAfterRemove.isEmpty
                    && countAfterRemove == 0 && sessionCount == 0
                report(scenario, "remove-empty", passed: removeOK,
                       detail: "id=\(addedID) recordBefore=\(recordBeforeRemove) expected=true "
                             + "listRecordsAfter=\(recordsAfterRemove.count) expected=0 "
                             + "countAfter=\(countAfterRemove) expected=0 "
                             + "sessionTorrents=\(sessionCount) expected=0")
                ok = ok && removeOK

                // ---- (6) magnet-dn --------------------------------------------------
                // The record appears immediately at the returned id; the
                // dn= name arrives at a refresh WITHOUT any network (D3 —
                // the only network-independent name assertion allowed).
                // NOTHING is asserted about peers, metadata arrival, or
                // progress (real-torrent caveat, plan.md step 7).
                let magnetID = try await commands.addMagnet(link: alpineMagnet)
                let magnetRecordAtAdd =
                    (await commands.list()).contains { $0.id == magnetID }
                var magnetNameOK = false
                var magnetNameSeen = "<none>"
                var waited4 = 0.0
                while waited4 < 2.5 {
                    await vm.refreshStatuses()
                    let records = await commands.list()
                    if let rec = records.first(where: { $0.id == magnetID }) {
                        magnetNameSeen = rec.displayName
                        magnetNameOK = rec.displayName == expectedDnName
                        if magnetNameOK { break }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited4 += 0.1
                }
                try await commands.remove(id: magnetID)
                let recordsFinal = await commands.list()
                let magnetGone = recordsFinal.isEmpty
                let magnetOK = magnetRecordAtAdd && magnetNameOK && magnetGone
                report(scenario, "magnet-dn", passed: magnetOK,
                       detail: "id=\(magnetID) recordAtAdd=\(magnetRecordAtAdd) expected=true "
                             + "displayName=[\(magnetNameSeen)] expected=[\(expectedDnName)] "
                             + "(dn= supplied, network-independent per D3) "
                             + "listEmptyAfterRemove=\(magnetGone) expected=true "
                             + "waitedS=\(seconds(waited4))")
                ok = ok && magnetOK

                // ---- (7) file-error --------------------------------------------------
                // A missing path throws the scripting layer's OWN error and
                // creates no row — a swallowed or mis-typed error fails here.
                let missingPath = tempDir.appendingPathComponent(
                    "does-not-exist.torrent").path
                var fileErrorOK = false
                var fileErrorOutcome = "did not throw (silent no-op)"
                do {
                    _ = try await commands.add(torrentFileAtPath: missingPath)
                } catch let error as ScriptingError {
                    if case .fileNotFound(let threwPath) = error, threwPath == missingPath {
                        fileErrorOK = true
                        fileErrorOutcome = "threw fileNotFound, path matches"
                    } else {
                        fileErrorOutcome = "wrong ScriptingError case: \(error)"
                    }
                } catch {
                    fileErrorOutcome = "wrong error type: \(type(of: error))"
                }
                let recordsAfterFileError = await commands.list()
                fileErrorOK = fileErrorOK && recordsAfterFileError.isEmpty
                report(scenario, "file-error", passed: fileErrorOK,
                       detail: "missingPath=[\(missingPath)] \(fileErrorOutcome) "
                             + "rowsAfter=\(recordsAfterFileError.count) expected=0")
                ok = ok && fileErrorOK

                // ---- (8) unknown-id-throws -------------------------------------------
                // start/stop with an id the session does not know must throw
                // TorrentListError.unknownTorrent carrying that id — the view
                // model's guard fires BEFORE any engine op, so this is
                // deterministic and adds nothing to the timing budget.
                let bogusID: TorrentID = "0123456789abcdef0123456789abcdef01234567"
                var startThrewUnknown = false
                var stopThrewUnknown = false
                var startOutcome = "did not throw (silent no-op)"
                var stopOutcome = "did not throw (silent no-op)"
                do {
                    try await commands.start(id: bogusID)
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
                    try await commands.stop(id: bogusID)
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

                await engine.stop()
                // Clean up: nothing test-generated may outlive the scenario.
                try? FileManager.default.removeItem(at: tempDir)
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
