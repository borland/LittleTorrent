import Foundation

// scriptingeA: the AE plumbing — descriptor codec, handler entry point, and
// the GUI bootstrap sequence — driven headlessly with synthesized
// NSAppleEventDescriptors through the same entry point NSAppleEventManager
// invokes (the handler is the test seam; there is no test-only path).
//
// Deliberate gap: the fresh-record stateLabel is NOT asserted — a fresh
// torrent's state depends on the default-flags window and is flake-prone.
// The pure mapping is pinned by RowPresentationTests.

extension SelfTest {

    /// A separate value type because ScriptingTorrentRecord's only
    /// initializer takes a TorrentRow, while the reply carries
    /// already-encoded presentation values.
    private struct AEListRecord {
        let id: String
        let displayName: String
        let progressText: String
        let stateLabel: String?
        let startEnabled: Bool?
        let stopEnabled: Bool?
    }

    /// The handler bridges synchronously by pumping the current run loop;
    /// this scenario's main thread pumps RunLoop.main in
    /// waitForMainActorFlag, so the @MainActor view-model work the handler
    /// awaits keeps running.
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

    private static func decodeReply(_ reply: NSAppleEventDescriptor)
        -> (status: String?, value: NSAppleEventDescriptor?, error: String?) {
        guard let envelope = reply.paramDescriptor(forKeyword: keyDirectObject) else {
            return (nil, nil, nil)
        }
        return (envelope.forKeyword(ScriptingAE.statusKeyword)?.stringValue,
                envelope.forKeyword(ScriptingAE.valueKeyword),
                envelope.forKeyword(ScriptingAE.errorKeyword)?.stringValue)
    }

    /// Any non-list value decodes to empty — a mis-typed reply then fails
    /// the record assertions instead of passing them vacuously.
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

    /// `scriptingeA`: the AE plumbing end to end over the real engine and
    /// the GUI bootstrap sequence — synthesized descriptors in, decoded
    /// replies out. Check 7 is a positive control: a bogus id must return
    /// an error rather than an empty success. Poll ceilings are failure
    /// evidence only, never a pass risk.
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

        // Real layout paths, torrent-name prefix included. Contents
        // irrelevant; the sizes are the evidence.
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

                // ---- (1) GUI bootstrap sequence, headlessly -----------------
                // The exact sequence AppSessionHolder.bootstrap performs,
                // temp dirs only — the real Application Support directory
                // is never touched.
                let environment = try AppEnvironment(resumeDirectory: tempDir)
                // Queue limits mirror the GUI bootstrap's wiring; this
                // scenario tests the AE surface, not the limits.
                try await environment.startSession(savePath: tempDir,
                                                   queueLimits: AppPreferences().queueLimits)
                // The library store lives in the engine's resume directory;
                // check 4's re-add needs the persisted record + blob.
                let viewModel = await TorrentListViewModel(
                    engine: environment.engine,
                    savePathProvider: { tempDir },
                    libraryStore: TorrentLibraryStore(directory: tempDir))
                await viewModel.attach()
                await viewModel.startPolling()
                let handler = ScriptingEventHandler(
                    commands: ScriptingCommands(viewModel: viewModel))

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
                // The poll loop never calls refreshStatuses() itself: the dn
                // name can only arrive if the bootstrap's refresh chain
                // (attach()'s wake-up + startPolling()'s timer) runs.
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
                // AE stop routes through the app-level Stop
                // (saveResumeData + removeTorrent) — "Stopped" is a label
                // only that path mints. Anti-vacuity: the pre-stop baseline
                // must NOT already be "Stopped".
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
                // stopEnabled is false ONLY for .stopped and nil-state rows,
                // so true proves the row is engine-held again. The specific
                // state is NOT asserted — a re-added torrent may read
                // checkingResumeData/queued/downloading.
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
                // A refresh pass that started before the remove can
                // transiently re-add the row — a later pass drops it — so
                // the row's absence is bounded-polled, not checked once.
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
                // The AE remove-and-delete returns before the async
                // disk-thread deletion finishes, so the on-disk effect is
                // bounded-polled.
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

                // The displayName arrives from the real engine's metadata
                // through the record mapping.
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
                // The view model's unknownTorrent guard must surface through
                // the executor as an error result, proving the handler
                // dispatches rather than answering everything.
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

                await viewModel.stopPolling()
                await environment.stopSession()
                try? FileManager.default.removeItem(at: tempDir)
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
