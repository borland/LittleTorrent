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
    ///     is 0, and the session's torrents() is empty. The absence is
    ///     BOUNDED-POLLED, not checked once: a refresh pass that started
    ///     before the remove can transiently re-add the row (the view
    ///     model's documented remove-vs-refresh race — the identical
    ///     hardening scriptingeA's checks 5/6 use; orchestrator confirmed
    ///     a 1/5 flake on the once-check).
    ///  6. `magnet-dn` — the alpine magnet: the record appears immediately
    ///     at the returned id, and a bounded-poll refresh fills
    ///     displayName with the `dn=` value WITHOUT any network (D3 — the
    ///     only network-independent name assertion allowed; NOTHING is
    ///     asserted about peers, metadata arrival, or progress) -> then
    ///     `remove <id>` empties the list (absence bounded-polled — same
    ///     race as check 5).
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
    /// was tight): bounded polls 4 x 2.5 s + 2 absence polls (checks 5/6,
    /// the remove-vs-refresh hardening) x 2.0 s = 14.0 s worst-case
    /// CEILING — the ceilings are only all hit when a predicate NEVER
    /// holds (a mutation or pathology), where the scenario fails anyway;
    /// the M1 mutation runs already established that an all-ceilings path
    /// can overrun the 15 s scenario timeout, which is accepted evidence
    /// of failure, not a pass risk. Every ceiling is a fallback only: each
    /// poll breaks as soon as its predicate holds, and in practice all six
    /// resolve in well under a second (test1's metadata is local,
    /// pause/resume settle immediately, the magnet's dn name is present at
    /// the first refresh — D3, and the removes drop their rows
    /// synchronously).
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
                // Bounded-poll the absence: a refresh pass that started
                // before the remove can transiently re-add the row (the
                // view model's documented remove-vs-refresh race — the
                // identical hardening scriptingeA's checks 5/6 use; the
                // once-check here was confirmed flaky 1/5). A later pass
                // drops the row once the torrent is gone from the session.
                var recordsAfterRemove: [ScriptingTorrentRecord] = []
                var countAfterRemove = -1
                var sessionCount = -1
                var removeSettled = false
                var waited5 = 0.0
                while waited5 < 2.0 {
                    recordsAfterRemove = await commands.list()
                    countAfterRemove = await commands.count()
                    sessionCount = await engine.torrents().count
                    if recordsAfterRemove.isEmpty && countAfterRemove == 0
                        && sessionCount == 0 {
                        removeSettled = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited5 += 0.1
                }
                let removeOK = recordBeforeRemove && removeSettled
                report(scenario, "remove-empty", passed: removeOK,
                       detail: "id=\(addedID) recordBefore=\(recordBeforeRemove) expected=true "
                             + "listRecordsAfter=\(recordsAfterRemove.count) expected=0 "
                             + "countAfter=\(countAfterRemove) expected=0 "
                             + "sessionTorrents=\(sessionCount) expected=0 "
                             + "waitedS=\(seconds(waited5))")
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
                // Bounded-poll the absence — the same remove-vs-refresh race
                // as check 5 (a refresh pass racing the remove can transiently
                // re-add the row; scriptingeA's checks 5/6 hardening).
                var recordsFinal: [ScriptingTorrentRecord] = []
                var magnetGone = false
                var waited6 = 0.0
                while waited6 < 2.0 {
                    recordsFinal = await commands.list()
                    if recordsFinal.isEmpty {
                        magnetGone = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited6 += 0.1
                }
                let magnetOK = magnetRecordAtAdd && magnetNameOK && magnetGone
                report(scenario, "magnet-dn", passed: magnetOK,
                       detail: "id=\(magnetID) recordAtAdd=\(magnetRecordAtAdd) expected=true "
                             + "displayName=[\(magnetNameSeen)] expected=[\(expectedDnName)] "
                             + "(dn= supplied, network-independent per D3) "
                             + "listEmptyAfterRemove=\(magnetGone) expected=true "
                             + "recordsFinal=\(recordsFinal.count) "
                             + "waitedNameS=\(seconds(waited4)) waitedRemoveS=\(seconds(waited6))")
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

// scriptingeA (piece 4b): the AE plumbing — descriptor codec, handler entry
// point, and the GUI bootstrap sequence — driven headlessly with synthesized
// NSAppleEventDescriptors through the SAME entry point NSAppleEventManager
// invokes (D6).

extension SelfTest {

    /// The scenario's view of one `list` reply record. Its own value type
    /// because ScriptingTorrentRecord's only initializer takes a TorrentRow,
    /// while the reply carries already-encoded presentation values.
    private struct AEListRecord {
        let id: String
        let displayName: String
        let progressText: String
        let stateLabel: String?
        let startEnabled: Bool?
        let stopEnabled: Bool?
    }

    /// Synthesizes a real AE for the given command (with an optional
    /// keyDirectObject string parameter) and drives it through the handler —
    /// the same entry point the event manager invokes (D6; the handler is
    /// the test seam, there is no test-only path). The handler bridges
    /// synchronously by pumping the current run loop; this scenario's main
    /// thread sits in waitForMainActorFlag pumping RunLoop.main, so the
    /// @MainActor view-model work the handler awaits keeps running.
    private static func sendAE(_ handler: ScriptingEventHandler,
                               eventID: UInt32,
                               param: String? = nil) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: ScriptingAE.eventClass, eventID: eventID,
            targetDescriptor: nil, returnID: -1 /* kAutoGenerateReturnID */,
            transactionID: 0 /* kAnyTransactionID */)
        if let param = param {
            event.setParam(NSAppleEventDescriptor(string: param),
                           forKeyword: keyDirectObject)
        }
        let reply = NSAppleEventDescriptor.appleEvent(
            withEventClass: ScriptingAE.eventClass, eventID: eventID,
            targetDescriptor: nil, returnID: -1, transactionID: 0)
        handler.handleAppleEvent(event, withReplyEvent: reply)
        return reply
    }

    /// Decodes the handler's reply envelope: status string, value
    /// descriptor, error message (the 'rslt'/'rval'/'rerr' keywords).
    private static func decodeReply(_ reply: NSAppleEventDescriptor)
        -> (status: String?, value: NSAppleEventDescriptor?, error: String?) {
        guard let envelope = reply.paramDescriptor(forKeyword: keyDirectObject) else {
            return (nil, nil, nil)
        }
        return (envelope.forKeyword(ScriptingAE.statusKeyword)?.stringValue,
                envelope.forKeyword(ScriptingAE.valueKeyword),
                envelope.forKeyword(ScriptingAE.errorKeyword)?.stringValue)
    }

    /// Decodes a `list` reply's value (an AE list of keyword records) into
    /// the scenario's record view. Any non-list value decodes to empty —
    /// which makes a mis-typed reply fail the record assertions, not pass
    /// them vacuously.
    private static func decodeRecords(_ value: NSAppleEventDescriptor?) -> [AEListRecord] {
        guard let value = value, value.descriptorType == typeAEList else { return [] }
        let itemCount = value.numberOfItems
        guard itemCount > 0 else { return [] }
        var records: [AEListRecord] = []
        for index in 1...itemCount {
            guard let item = value.atIndex(index),
                  let id = item.forKeyword(ScriptingAE.idKeyword)?.stringValue,
                  let name = item.forKeyword(ScriptingAE.nameKeyword)?.stringValue,
                  let progress = item.forKeyword(ScriptingAE.progressKeyword)?.stringValue
            else { continue }
            records.append(AEListRecord(
                id: id,
                displayName: name,
                progressText: progress,
                stateLabel: item.forKeyword(ScriptingAE.stateKeyword)?.stringValue,
                startEnabled: item.forKeyword(ScriptingAE.startEnabledKeyword)?.booleanValue,
                stopEnabled: item.forKeyword(ScriptingAE.stopEnabledKeyword)?.booleanValue))
        }
        return records
    }

    /// `scriptingeA` (piece 4b): the AE plumbing end to end, headlessly —
    /// synthesized descriptors in, decoded replies out, through the handler
    /// entry point the event manager invokes, over the REAL engine and the
    /// GUI bootstrap sequence.
    ///
    /// Checks:
    ///  1. `bootstrap-list-empty` — the GUI bootstrap sequence (spec part 1:
    ///     AppEnvironment(resumeDirectory:) -> startSession -> view model ->
    ///     attach() AFTER start -> startPolling(), the exact sequence
    ///     TorrentListContainerView.bootstrap performs — 3e :70-74, first
    ///     scenario ever to exercise it, B7) with temp dirs only; then AE
    ///     `list` decodes to the empty list and AE `count` to 0 (spec parts
    ///     1+2: real Foundation synthesis — listDescriptor/param descriptors
    ///     — through the entry point).
    ///  2. `magnet-dn-via-ae` — the alpine magnet added THROUGH THE AE PATH;
    ///     bounded-poll `list` through the AE path until the `dn` name
    ///     arrives (D3 — network-independent). The poll loop never calls
    ///     refreshStatuses() itself: the refresh chain (attach()'s event
    ///     wake-up + startPolling()'s timer) must do the work — this is the
    ///     wake-up + refresh chain proven at AE level.
    ///  3. `stop-paused-via-ae` — AE `stop` -> bounded poll -> stateLabel
    ///     "Paused", startEnabled true / stopEnabled false. The executor's
    ///     stop routes through vm.stop's setAutoManage(false)+pause ordering
    ///     (D1) — a bare-pause mutation reads Queued, not Paused (3c-M5).
    ///  4. `start-active-via-ae` — AE `start` -> bounded poll -> stopEnabled
    ///     true (== state.isActive, B2 — the ACTIVE SEMANTIC, never a
    ///     specific state: D2's default_flags window); stateLabel printed as
    ///     evidence only.
    ///  5. `remove-gone-via-ae` — the record exists before the remove
    ///     (check 4 pinned it); AE `remove` -> AE `list` is empty,
    ///     bounded-polled (a refresh pass racing the remove can transiently
    ///     re-add the row — the view model's documented occurrence; a later
    ///     pass drops it once the torrent is gone from the session).
    ///  6. `delete-files-via-ae` — the test1 fixture layout pre-created on
    ///     disk (anti-vacuity: all four files exist at their fixture sizes
    ///     BEFORE the remove); AE `add torrent file` -> AE `remove and delete
    ///     files` -> bounded poll for the on-disk effect (D4: deletion is
    ///     ASYNC on the disk thread and unconditional over the layout paths,
    ///     which carry the torrent-name prefix) TOGETHER WITH the row gone
    ///     (same race as check 5).
    ///  7. `unknown-id-error` — POSITIVE CONTROL (spec part 5): AE `start`
    ///     with a bogus id returns an ERROR result (status "error", message
    ///     carrying the id) — proves the handler dispatches through the
    ///     executor and the view model's guard, rather than answering
    ///     everything.
    ///
    /// Threading: the handler's sync bridge pumps the current run loop (D3/
    /// A4 — never DispatchSemaphore; 2f). The driving Task runs on the
    /// cooperative pool while the main thread pumps RunLoop.main in
    /// waitForMainActorFlag, so @MainActor work and engine event delivery
    /// both run; each AE call's internal pump resolves in milliseconds.
    ///
    /// Timing budget (B6 — 3b's 5+10 s was called tight; 4a's bounded-poll
    /// ceilings are the proven shape): FIVE bounded polls — magnet-dn 2.5 s,
    /// stop-paused 2.0 s, start-active 2.0 s, remove-gone 2.0 s,
    /// delete-files 2.5 s — = 11.0 s worst-case CEILING, plus engine
    /// start/adds/teardown (~1-2 s) — under the 15 s scenario timeout and
    /// the 20 s watchdog. The 2.0 s ceilings cover the worst observed
    /// refresh path (the M3a mutation run, timer-only refreshes, resolved
    /// at 0.9-1.0 s: one 1 s timer tick plus settle time) with margin;
    /// real runs with the full bootstrap resolve every poll at waitedS
    /// 0.0-0.4 (test1's metadata is local, the magnet's dn name is present
    /// at the first refresh — D3). Every ceiling is a fallback only: each
    /// poll breaks as soon as its predicate holds.
    static func scriptingeAScenario(_ scenario: String) -> Bool {
        let alpineMagnet = "magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84&dn=alpine-standard-3.24.1-x86_64.iso"
        let expectedDnName = "alpine-standard-3.24.1-x86_64.iso"
        let bogusID: TorrentID = "0123456789abcdef0123456789abcdef01234567"

        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fileFixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("test1.torrent")

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-scriptingeA-\(UUID().uuidString)", isDirectory: true)

        // The test1 fixture-layout files for the delete-files check (D4's
        // targets — the REAL layout paths, torrent-name prefix included;
        // 3d's correction note applies). Contents irrelevant, sizes are the
        // evidence.
        let test1Files: [(String, Int)] = [
            ("test1/a", 51200), ("test1/b", 18), ("test1/c", 19), ("test1/d", 53248),
        ]

        let scenarioFinished = SyncFlag()
        let outcome = SyncFlag()

        Task {
            defer { scenarioFinished.value = true }
            var ok = true
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

                // ---- (1) GUI bootstrap sequence, headlessly (spec part 1) ----
                // The exact sequence TorrentListContainerView.bootstrap
                // performs (3e :70-74): composition root -> start session ->
                // view model -> attach() AFTER start (3b) -> startPolling().
                // Temp dirs only — the real Application Support directory is
                // never touched.
                let environment = try AppEnvironment(resumeDirectory: tempDir)
                try await environment.startSession(savePath: tempDir)
                let viewModel = await TorrentListViewModel(
                    engine: environment.engine, savePath: tempDir)
                await viewModel.attach()
                await viewModel.startPolling()
                let handler = ScriptingEventHandler(
                    commands: ScriptingCommands(viewModel: viewModel))

                // Pre-create the delete-files fixture layout BEFORE the adds
                // (3d's pattern: the torrents never check, the sizes are the
                // evidence).
                for (rel, size) in test1Files {
                    let url = tempDir.appendingPathComponent(rel)
                    try FileManager.default.createDirectory(
                        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(repeating: 0x41, count: size).write(to: url)
                }

                // ---- check 1: bootstrap-list-empty -------------------------
                let listReply = sendAE(handler, eventID: ScriptingAE.list)
                let listDecoded = decodeReply(listReply)
                let recordsAtStart = decodeRecords(listDecoded.value)
                let countDecoded = decodeReply(sendAE(handler, eventID: ScriptingAE.count))
                let countAtStart = countDecoded.value?.int32Value ?? -1
                let emptyOK = listDecoded.status == ScriptingAE.statusOK
                    && recordsAtStart.isEmpty
                    && countDecoded.status == ScriptingAE.statusOK
                    && countAtStart == 0
                report(scenario, "bootstrap-list-empty", passed: emptyOK,
                       detail: "bootstrap=AppEnvironment->startSession->viewModel->attach->startPolling "
                             + "listStatus=[\(listDecoded.status ?? "<none>")] expected=[ok] "
                             + "listRecords=\(recordsAtStart.count) expected=0 "
                             + "countStatus=[\(countDecoded.status ?? "<none>")] expected=[ok] "
                             + "count=\(countAtStart) expected=0")
                ok = ok && emptyOK

                // ---- check 2: magnet-dn-via-ae ------------------------------
                // The magnet added THROUGH THE AE PATH; the poll loop drives
                // `list` through the AE path only — no refreshStatuses() here.
                // The dn name can only arrive if the bootstrap's refresh chain
                // (attach()'s event wake-up + startPolling()'s timer) runs:
                // this is the wake-up + refresh chain proven at AE level (D3 —
                // the dn name is network-independent; NOTHING is asserted
                // about peers, metadata arrival, or progress).
                let addDecoded = decodeReply(
                    sendAE(handler, eventID: ScriptingAE.addMagnet, param: alpineMagnet))
                let magnetID = addDecoded.value?.stringValue ?? ""
                let addedOK = addDecoded.status == ScriptingAE.statusOK && !magnetID.isEmpty
                var magnetNameOK = false
                var magnetNameSeen = "<none>"
                var waited = 0.0
                while waited < 2.5 {
                    let records = decodeRecords(
                        decodeReply(sendAE(handler, eventID: ScriptingAE.list)).value)
                    if let rec = records.first(where: { $0.id == magnetID }) {
                        magnetNameSeen = rec.displayName
                        magnetNameOK = magnetNameSeen == expectedDnName
                        if magnetNameOK { break }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }
                let magnetOK = addedOK && magnetNameOK
                report(scenario, "magnet-dn-via-ae", passed: magnetOK,
                       detail: "id=\(magnetID) addStatus=[\(addDecoded.status ?? "<none>")] expected=[ok] "
                             + "displayName=[\(magnetNameSeen)] expected=[\(expectedDnName)] "
                             + "(dn= supplied, network-independent per D3; refresh chain = attach() wake-up + startPolling timer) "
                             + "waitedS=\(seconds(waited))")
                ok = ok && magnetOK

                // ---- check 3: stop-paused-via-ae -----------------------------
                // Baseline: a fresh magnet reads Queued (auto-managed — D2),
                // never Paused, so "stop -> Paused" cannot be vacuous. The
                // AE stop routes through the executor -> vm.stop's
                // setAutoManage(false)+pause ordering (D1); a bare-pause
                // mutation reads Queued here (3c-M5).
                let stopDecoded = decodeReply(
                    sendAE(handler, eventID: ScriptingAE.stop, param: magnetID))
                var stoppedOK = false
                var stoppedRecord: AEListRecord?
                var waited2 = 0.0
                while waited2 < 2.0 {
                    let records = decodeRecords(
                        decodeReply(sendAE(handler, eventID: ScriptingAE.list)).value)
                    if let rec = records.first(where: { $0.id == magnetID }) {
                        stoppedRecord = rec
                        stoppedOK = rec.stateLabel == "Paused"
                            && rec.startEnabled == true && rec.stopEnabled == false
                        if stoppedOK { break }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited2 += 0.1
                }
                let stopOK = stopDecoded.status == ScriptingAE.statusOK && stoppedOK
                report(scenario, "stop-paused-via-ae", passed: stopOK,
                       detail: "id=\(magnetID) stopStatus=[\(stopDecoded.status ?? "<none>")] expected=[ok] "
                             + "baseline=Queued (never paused while auto-managed) "
                             + "stateLabel=[\(stoppedRecord?.stateLabel ?? "<nil>")] expected=[Paused] "
                             + "startEnabled=\(boolText(stoppedRecord?.startEnabled)) expected=true "
                             + "stopEnabled=\(boolText(stoppedRecord?.stopEnabled)) expected=false "
                             + "waitedS=\(seconds(waited2))")
                ok = ok && stopOK

                // ---- check 4: start-active-via-ae ----------------------------
                // After stop, auto-manage is cleared, so resume is
                // deterministic (2i). Assert the ACTIVE SEMANTIC via
                // stopEnabled (== state.isActive per B2) and NOT a specific
                // state — the default_flags window burned 2f/2i (D2).
                let startDecoded = decodeReply(
                    sendAE(handler, eventID: ScriptingAE.start, param: magnetID))
                var activeOK = false
                var activeRecord: AEListRecord?
                var waited3 = 0.0
                while waited3 < 2.0 {
                    let records = decodeRecords(
                        decodeReply(sendAE(handler, eventID: ScriptingAE.list)).value)
                    if let rec = records.first(where: { $0.id == magnetID }) {
                        activeRecord = rec
                        activeOK = rec.stopEnabled == true && rec.startEnabled == false
                        if activeOK { break }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited3 += 0.1
                }
                let startOK = startDecoded.status == ScriptingAE.statusOK && activeOK
                report(scenario, "start-active-via-ae", passed: startOK,
                       detail: "id=\(magnetID) startStatus=[\(startDecoded.status ?? "<none>")] expected=[ok] "
                             + "stopEnabled=\(boolText(activeRecord?.stopEnabled)) expected=true "
                             + "(== state.isActive; specific state NOT asserted) "
                             + "startEnabled=\(boolText(activeRecord?.startEnabled)) expected=false "
                             + "stateLabel=[\(activeRecord?.stateLabel ?? "<nil>")] (evidence) "
                             + "waitedS=\(seconds(waited3))")
                ok = ok && startOK

                // ---- check 5: remove-gone-via-ae ------------------------------
                // The record must exist BEFORE the remove (check 4 pinned it
                // at this very id), or "empty" proves nothing. The remove
                // drops the row synchronously, BUT a refresh pass that
                // started before the remove can transiently re-add it — the
                // view model's documented removal-racing-a-refresh occurrence
                // (TorrentListViewModel's header: "a later pass ... drops it
                // once it is gone from the session"). The row's absence is
                // therefore bounded-polled, not checked once — the same
                // assertion shape 3d used for the async delete. (Found by
                // this scenario's first full verification run: check 6 hit
                // the race at rowGone=false, waitedS=0.0; check 5 had the
                // identical exposure.)
                let removeDecoded = decodeReply(
                    sendAE(handler, eventID: ScriptingAE.remove, param: magnetID))
                var rowGone = false
                var waited5 = 0.0
                var recordsAfterRemove: [AEListRecord] = []
                while waited5 < 2.0 {
                    recordsAfterRemove = decodeRecords(
                        decodeReply(sendAE(handler, eventID: ScriptingAE.list)).value)
                    if recordsAfterRemove.isEmpty {
                        rowGone = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited5 += 0.1
                }
                let removeOK = removeDecoded.status == ScriptingAE.statusOK
                    && activeRecord != nil && rowGone
                report(scenario, "remove-gone-via-ae", passed: removeOK,
                       detail: "id=\(magnetID) removeStatus=[\(removeDecoded.status ?? "<none>")] expected=[ok] "
                             + "recordBefore=\(activeRecord != nil) expected=true "
                             + "listRecordsAfter=\(recordsAfterRemove.count) expected=0 "
                             + "waitedS=\(seconds(waited5))")
                ok = ok && removeOK

                // ---- check 6: delete-files-via-ae -----------------------------
                // D4 semantics at AE level: the layout files were
                // pre-created (anti-vacuity below), the AE remove-and-delete
                // returns before the async disk-thread deletion finishes, so
                // the on-disk effect is bounded-polled — with existence
                // evidence printed, not assumed.
                var presentProblems: [String] = []
                var presentLabels: [String] = []
                for (rel, size) in test1Files {
                    let url = tempDir.appendingPathComponent(rel)
                    let label = existenceLabel(url)
                    presentLabels.append("\(rel)=\(label)")
                    let actual = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                    if actual != size {
                        presentProblems.append("\(rel)=[\(label)] want \(size)B")
                    }
                }
                let filesPresent = presentProblems.isEmpty
                let fileAddDecoded = decodeReply(sendAE(
                    handler, eventID: ScriptingAE.addTorrentFile, param: fileFixtureURL.path))
                let fileID = fileAddDecoded.value?.stringValue ?? ""
                let fileDeleteDecoded = decodeReply(sendAE(
                    handler, eventID: ScriptingAE.removeAndDeleteFiles, param: fileID))
                // D4: the deletion is ASYNC on the disk thread, and the row
                // drop shares check 5's removal-racing-a-refresh exposure —
                // both effects are bounded-polled TOGETHER, never checked
                // once (3d's lesson, restated).
                var filesGone = false
                var rowGoneAfterDelete = false
                var waited4 = 0.0
                var recordsAfterDelete: [AEListRecord] = []
                while waited4 < 2.5 {
                    let allGone = test1Files.allSatisfy {
                        !FileManager.default.fileExists(
                            atPath: tempDir.appendingPathComponent($0.0).path)
                    }
                    recordsAfterDelete = decodeRecords(
                        decodeReply(sendAE(handler, eventID: ScriptingAE.list)).value)
                    if allGone && recordsAfterDelete.isEmpty {
                        filesGone = true
                        rowGoneAfterDelete = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited4 += 0.1
                }
                let deleteOK = filesPresent
                    && fileAddDecoded.status == ScriptingAE.statusOK && !fileID.isEmpty
                    && fileDeleteDecoded.status == ScriptingAE.statusOK
                    && filesGone && rowGoneAfterDelete
                let goneLabels = test1Files.map {
                    "\($0.0)=\(existenceLabel(tempDir.appendingPathComponent($0.0)))"
                }.joined(separator: " ")
                report(scenario, "delete-files-via-ae", passed: deleteOK,
                       detail: "id=\(fileID) addStatus=[\(fileAddDecoded.status ?? "<none>")] "
                             + "deleteStatus=[\(fileDeleteDecoded.status ?? "<none>")] expected=[ok] "
                             + "before=[\(presentLabels.joined(separator: " "))] "
                             + (filesPresent ? "" : "problems=[\(presentProblems.joined(separator: "; "))] ")
                             + "after=[\(goneLabels)] expected=ABSENT "
                             + "saveDirListing=[\(saveDirListing(tempDir))] "
                             + "rowGone=\(boolText(rowGoneAfterDelete)) expected=true "
                             + "waitedS=\(seconds(waited4))")
                ok = ok && deleteOK

                // ---- check 7: unknown-id-error (POSITIVE CONTROL) -------------
                // The handler must dispatch, not answer everything: a bogus id
                // returns an ERROR result — the view model's unknownTorrent
                // guard surfacing through the executor into the AE envelope.
                let unknownDecoded = decodeReply(
                    sendAE(handler, eventID: ScriptingAE.start, param: bogusID))
                let unknownIDMentioned =
                    unknownDecoded.error?.contains(bogusID) ?? false
                let unknownOK = unknownDecoded.status == ScriptingAE.statusError
                    && unknownIDMentioned
                report(scenario, "unknown-id-error", passed: unknownOK,
                       detail: "bogusID=\(bogusID) "
                             + "status=[\(unknownDecoded.status ?? "<none>")] expected=[error] "
                             + "error=[\(unknownDecoded.error ?? "<none>")] "
                             + "mentionsID=\(boolText(unknownIDMentioned)) expected=true")
                ok = ok && unknownOK

                // Tear down: stop the refresh timer, stop the session, remove
                // the temp dirs — nothing test-generated may outlive the
                // scenario.
                await viewModel.stopPolling()
                await environment.stopSession()
                try? FileManager.default.removeItem(at: tempDir)
            } catch {
                report(scenario, "execution", passed: false, detail: "error: \(error)")
                ok = false
            }
            outcome.value = ok
        }

        // Main thread: pump the run loop so @MainActor work (the view model,
        // the engine's event delivery, the AE handler's bridged awaits) can
        // run, until the driving Task finishes.
        if !waitForMainActorFlag(scenarioFinished, timeout: 15) {
            report(scenario, "execution", passed: false,
                   detail: "scenario did not finish within 15s")
        }
        return outcome.value
    }
}
