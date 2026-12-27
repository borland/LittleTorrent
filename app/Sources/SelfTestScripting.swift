import Foundation

// scriptingeA (piece 4b): the AE plumbing — descriptor codec, handler entry
// point, and the GUI bootstrap sequence — driven headlessly with synthesized
// NSAppleEventDescriptors through the SAME entry point NSAppleEventManager
// invokes (D6).
//
// 2026-12-26 selftest trim: the `scripting` scenario (piece 4a — the same
// executor logic driven without the AE layer) was retired; its inventory is
// unit-proven (ScriptingCommandsTests: fileNotFound, list mapping, the
// unknown-id guard, the deleteFiles pass-through; ScriptingTorrentRecordTests:
// the record mapping) and its real-engine legs run through the AE path kept
// here — `scriptingeA` drives the SAME executor through the handler entry
// point, and check 6 now also pins the added file's displayName (the
// retired scenario's add-file-list leg). One sub-fact of the old
// add-file-list check is NOT re-pinned: its fresh-record stateLabel
// "Queued" + startEnabled/stopEnabled triple — the pure mapping is pinned
// by RowPresentationTests (testRowQueuedEnablement, testIsActiveMapping),
// the real-engine fresh state stays "not paused" per `addremove`/
// `library`, and asserting an exact fresh state on the real engine is
// the D2 default-flags window doctrine warns against (flake-prone).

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
    ///     AppSessionHolder.bootstrap performs — 3e :70-74, first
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
    ///  3. `stop-stopped-via-ae` (re-pinned by the 2026-12-27 pause/stop
    ///     fix) — AE `stop` -> bounded poll -> stateLabel "Stopped",
    ///     startEnabled true / stopEnabled false. The executor's stop routes
    ///     through vm.stop's app-level Stop (saveResumeData THEN
    ///     removeTorrent); "Stopped" can only be produced by that path, and
    ///     the pre-stop baseline (printed) proves the row was NOT already
    ///     stopped. The scenario's view model now carries a real
    ///     TorrentLibraryStore (the GUI bootstrap's wiring) — check 4's
    ///     re-add needs the persisted record + blob.
    ///  4. `start-readd-via-ae` (re-pinned) — AE `start` on the STOPPED row
    ///     -> the view model's re-add path -> bounded poll -> stopEnabled
    ///     true AND stateLabel != "Stopped" (the row is engine-held again;
    ///     stopEnabled is false exactly for .stopped and nil-state rows, so
    ///     true proves the re-add landed and a refresh observed it). The
    ///     SPECIFIC state is NOT asserted — D2's default_flags window (a
    ///     re-added torrent may read checking/queued/downloading);
    ///     stateLabel/startEnabled printed as evidence.
    ///  5. `remove-gone-via-ae` — the record exists before the remove
    ///     (check 4 pinned it); AE `remove` -> AE `list` is empty,
    ///     bounded-polled (a refresh pass racing the remove can transiently
    ///     re-add the row — the view model's documented occurrence; a later
    ///     pass drops it once the torrent is gone from the session).
    ///  6. `delete-files-via-ae` — the test1 fixture layout pre-created on
    ///     disk (anti-vacuity: all four files exist at their fixture sizes
    ///     BEFORE the remove); AE `add torrent file` -> bounded-poll AE
    ///     `list` until the record shows the fixture's exact displayName
    ///     "test1" (the retired `scripting` scenario's add-file-list leg,
    ///     folded in: the real engine's metadata through the record mapping)
    ///     -> AE `remove and delete files` -> bounded poll for the on-disk
    ///     effect (D4: deletion is ASYNC on the disk thread and
    ///     unconditional over the layout paths, which carry the
    ///     torrent-name prefix) TOGETHER WITH the row gone (same race as
    ///     check 5).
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
    /// ceilings are the proven shape): SIX bounded polls — magnet-dn 2.5 s,
    /// stop-stopped 2.0 s, start-readd 2.0 s, remove-gone 2.0 s,
    /// add-file-record 2.5 s (the 2026-12-26 trim folded the retired
    /// `scripting` scenario's add-file-list leg in here), delete-files
    /// 2.5 s — = 13.5 s worst-case CEILING, plus engine start/adds/
    /// teardown (~1-2 s). An all-ceiling path could brush the 15 s
    /// scenario timeout — accepted as evidence of FAILURE, never a pass
    /// risk: real runs resolve every poll at waitedS 0.0-0.4 (the
    /// ceilings below are fallbacks only). The 2.0 s ceilings cover the worst observed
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
                // The exact sequence AppSessionHolder.bootstrap
                // performs (3e :70-74): composition root -> start session ->
                // view model -> attach() AFTER start (3b) -> startPolling().
                // Temp dirs only — the real Application Support directory is
                // never touched.
                let environment = try AppEnvironment(resumeDirectory: tempDir)
                // The queue limits mirror the GUI bootstrap's wiring (it
                // passes the LOADED preferences' limits); the documented
                // defaults are the single-source value here — this scenario
                // tests the AE surface, not the limits (the session scenario
                // pins those).
                try await environment.startSession(savePath: tempDir,
                                                   queueLimits: AppPreferences().queueLimits)
                // The GUI bootstrap's wiring (AppSessionHolder.bootstrap):
                // the library store lives in the engine's resume directory.
                // Check 3's stop and check 4's re-add need it — the record +
                // blob are the re-add's durable source (the 2026-12-27
                // pause/stop fix's start-on-stopped path).
                let viewModel = await TorrentListViewModel(
                    engine: environment.engine,
                    savePathProvider: { tempDir },
                    libraryStore: TorrentLibraryStore(directory: tempDir))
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

                // ---- check 3: stop-stopped-via-ae ----------------------------
                // Re-pinned by the 2026-12-27 pause/stop fix: AE stop is now
                // the app-level Stop (saveResumeData + removeTorrent), so the
                // row reads "Stopped" — a label the OLD stop path could never
                // produce (it read "Paused"). Anti-vacuity: the pre-stop
                // baseline is read and printed — the row must NOT already be
                // "Stopped" (a fresh magnet reads Queued/checking, never
                // Stopped: only the new stop path mints that label).
                let baselineRecords = decodeRecords(
                    decodeReply(sendAE(handler, eventID: ScriptingAE.list)).value)
                let baselineLabel = baselineRecords
                    .first(where: { $0.id == magnetID })?.stateLabel ?? "<nil>"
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
                        stoppedOK = rec.stateLabel == "Stopped"
                            && rec.startEnabled == true && rec.stopEnabled == false
                        if stoppedOK { break }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited2 += 0.1
                }
                let baselineNotStopped = baselineLabel != "Stopped"
                let stopOK = stopDecoded.status == ScriptingAE.statusOK
                    && stoppedOK && baselineNotStopped
                report(scenario, "stop-stopped-via-ae", passed: stopOK,
                       detail: "id=\(magnetID) stopStatus=[\(stopDecoded.status ?? "<none>")] expected=[ok] "
                             + "baselineStateLabel=[\(baselineLabel)] expected=[not Stopped] "
                             + "stateLabel=[\(stoppedRecord?.stateLabel ?? "<nil>")] expected=[Stopped] "
                             + "startEnabled=\(boolText(stoppedRecord?.startEnabled)) expected=true "
                             + "stopEnabled=\(boolText(stoppedRecord?.stopEnabled)) expected=false "
                             + "waitedS=\(seconds(waited2))")
                ok = ok && stopOK

                // ---- check 4: start-readd-via-ae -----------------------------
                // AE start on the STOPPED row = the view model's re-add path
                // (record + resume blob from the library store wired in
                // check 3's setup). Assertions: stopEnabled true (false ONLY
                // for .stopped and nil-state rows — true proves the row is
                // engine-held again and a refresh observed it) AND stateLabel
                // != "Stopped" (the row left the stopped state). The specific
                // state is NOT asserted — D2's default_flags window (a
                // re-added torrent may read checkingResumeData/queued/
                // downloading); stateLabel/startEnabled are evidence only.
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
                        activeOK = rec.stopEnabled == true
                            && rec.stateLabel != "Stopped"
                        if activeOK { break }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited3 += 0.1
                }
                let startOK = startDecoded.status == ScriptingAE.statusOK && activeOK
                report(scenario, "start-readd-via-ae", passed: startOK,
                       detail: "id=\(magnetID) startStatus=[\(startDecoded.status ?? "<none>")] expected=[ok] "
                             + "stopEnabled=\(boolText(activeRecord?.stopEnabled)) expected=true "
                             + "(engine-held again; specific state NOT asserted per D2) "
                             + "stateLabel=[\(activeRecord?.stateLabel ?? "<nil>")] expected=[not Stopped] "
                             + "startEnabled=\(boolText(activeRecord?.startEnabled)) (evidence) "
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

                // The added file must be VISIBLE through the AE `list` path
                // with the fixture's exact displayName BEFORE the delete —
                // the retired `scripting` scenario's add-file-list leg,
                // folded in here (2026-12-26 trim): the name arrives from
                // the REAL engine's metadata through the record mapping,
                // and the bounded poll (check 2's discipline) tolerates the
                // refresh-chain latency.
                var fileRecordOK = false
                var fileRecordSeen = "<none>"
                var waitedFile = 0.0
                while waitedFile < 2.5 {
                    let records = decodeRecords(
                        decodeReply(sendAE(handler, eventID: ScriptingAE.list)).value)
                    if let rec = records.first(where: { $0.id == fileID }) {
                        fileRecordSeen = rec.displayName
                        fileRecordOK = rec.displayName == "test1"
                        if fileRecordOK { break }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waitedFile += 0.1
                }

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
                    && fileRecordOK
                    && fileDeleteDecoded.status == ScriptingAE.statusOK
                    && filesGone && rowGoneAfterDelete
                let goneLabels = test1Files.map {
                    "\($0.0)=\(existenceLabel(tempDir.appendingPathComponent($0.0)))"
                }.joined(separator: " ")
                report(scenario, "delete-files-via-ae", passed: deleteOK,
                       detail: "id=\(fileID) addStatus=[\(fileAddDecoded.status ?? "<none>")] "
                             + "deleteStatus=[\(fileDeleteDecoded.status ?? "<none>")] expected=[ok] "
                             + "displayNameBeforeDelete=[\(fileRecordSeen)] expected=[test1] "
                             + "before=[\(presentLabels.joined(separator: " "))] "
                             + (filesPresent ? "" : "problems=[\(presentProblems.joined(separator: "; "))] ")
                             + "after=[\(goneLabels)] expected=ABSENT "
                             + "saveDirListing=[\(saveDirListing(tempDir))] "
                             + "rowGone=\(boolText(rowGoneAfterDelete)) expected=true "
                             + "waitedS=\(seconds(waitedFile))+\(seconds(waited4))")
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
