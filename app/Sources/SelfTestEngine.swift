import Foundation

// sessionScenario, addremoveScenario, alertsScenario, resumeScenario — new
// scenarios of this functionality go here, and get registered in
// SelfTest.swift's registry.
//
// Deliberate gaps: the per-torrent speed-limit/queue-position bridge
// surface has no app caller, so it is not selftested — nor does the
// bare pause() bridge member (the Pause FEATURE was removed; only
// legacy-library restores still read a `.paused` state, which the
// `library` scenario's restore-paused check covers).

extension SelfTest {
    /// `session`: the bridge chain end to end — libtorrent's version is
    /// reachable through Swift -> Obj-C++ -> libtorrent (pinned at
    /// 2.1.3.0), capabilities are honest, start/stop is clean, and the
    /// queue-limits surface is proven against real libtorrent (it is
    /// peer-independent by construction: deterministic locally). Poll
    /// ceilings are failure evidence only, never a pass risk.
    static func sessionScenario(_ scenario: String) -> Bool {
        let expectedVersion = "2.1.3.0"

        let engine = LibTorrentEngine()

        let version = engine.engineInfo.versionString
        let versionOK = version == expectedVersion
        report(scenario, "version", passed: versionOK, detail: version)

        let caps = engine.capabilities
        let expectedCaps: EngineCapabilities = [.dht, .peerEncryptionMSEPE]
        let capsOK = caps == expectedCaps
        report(scenario, "capabilities", passed: capsOK, detail: capabilityDetail(caps))

        // Scenarios are sync closures that terminate the process, so bridge
        // the async engine API with a semaphore: the Task runs on the
        // cooperative pool, not the blocked main thread, so this cannot
        // deadlock.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-session-\(UUID().uuidString)", isDirectory: true)
        let lifecycleOK = SyncFlag()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            defer { semaphore.signal() }
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let settings = SessionSettings(savePath: tempDir, resumeDirectory: tempDir)
                try await engine.start(settings: settings)
                await engine.stop()
                lifecycleOK.value = true
            } catch {
                report(scenario, "lifecycle", passed: false, detail: "error: \(error)")
            }
        }
        semaphore.wait()
        if lifecycleOK.value {
            report(scenario, "lifecycle", passed: true,
                   detail: "start+stop ok (savePath: \(tempDir.path))")
        }

        // ---- Queue-management legs ----------------
        // Enforcement needs the test1 fixture — same LT_FIXTURE_DIR contract
        // as `addremove`/`library`.
        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("test1.torrent")

        let queueEngine = LibTorrentEngine()
        let queueBase = tempDir.appendingPathComponent("queue", isDirectory: true)
        let queueSave = queueBase.appendingPathComponent("save", isDirectory: true)
        let queueResume = queueBase.appendingPathComponent("resume", isDirectory: true)
        let queueOutcome = SyncFlag()
        let queueSemaphore = DispatchSemaphore(value: 0)
        Task {
            defer { queueSemaphore.signal() }
            var ok = true
            do {
                try FileManager.default.createDirectory(at: queueSave, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: queueResume, withIntermediateDirectories: true)

                // Distinctive values (2 downloads / unlimited seeds) so a
                // construction that dropped or swapped them cannot pass.
                try await queueEngine.start(settings: SessionSettings(
                    savePath: queueSave,
                    resumeDirectory: queueResume,
                    maxActiveDownloads: 2,
                    maxActiveSeeds: nil))
                let constructed = await queueEngine.queueLimits()
                let constructionOK = constructed.maxActiveDownloads == 2
                    && constructed.maxActiveSeeds == nil
                report(scenario, "queue-limits-construction", passed: constructionOK,
                       detail: "want downloads=2 seeds=unlimited(nil); "
                             + "read-back downloads=\(constructed.maxActiveDownloads.map(String.init) ?? "nil") "
                             + "seeds=\(constructed.maxActiveSeeds.map(String.init) ?? "nil")")
                ok = ok && constructionOK

                // Polled — the write is an async_call inside libtorrent.
                await queueEngine.setQueueLimits(
                    QueueLimits(maxActiveDownloads: 1, maxActiveSeeds: 4))
                var liveWaited = 0.0
                var live = constructed
                var liveOK = false
                while liveWaited < 2.0 {
                    live = await queueEngine.queueLimits()
                    if live.maxActiveDownloads == 1 && live.maxActiveSeeds == 4 {
                        liveOK = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    liveWaited += 0.1
                }
                report(scenario, "queue-limits-live", passed: liveOK,
                       detail: "want downloads=1 seeds=4 after setQueueLimits; "
                             + "read-back downloads=\(live.maxActiveDownloads.map(String.init) ?? "nil") "
                             + "seeds=\(live.maxActiveSeeds.map(String.init) ?? "nil") "
                             + "waitedS=\(seconds(liveWaited))")
                ok = ok && liveOK

                // Neither torrent has data on disk, so checking finds
                // nothing and both reach the downloading queue. The
                // partproof torrent is hand-built (no announce key) with a
                // distinct info-hash from the fixture.
                let fixtureData = try Data(contentsOf: fixtureURL)
                let fileID = try await queueEngine.addTorrent(
                    data: fixtureData,
                    options: TorrentAddOptions(savePath: queueSave))
                let partproofID = try await queueEngine.addTorrent(
                    data: partproofTorrentData(),
                    options: TorrentAddOptions(savePath: queueSave))
                let queueIDs = [fileID, partproofID]

                var parkWaited = 0.0
                var parkOK = false
                var parkDetail = "timeout"
                while parkWaited < 5.0 {
                    var queued: [String] = []
                    var states: [String] = []
                    for id in queueIDs {
                        if let torrent = await queueEngine.torrent(id: id),
                           let status = try? await torrent.status() {
                            states.append("\(stateName(status.state))")
                            if status.state == .queued { queued.append(id) }
                        }
                    }
                    parkDetail = "states=[\(states.joined(separator: " "))]"
                    if queued.count == 1 {
                        parkOK = true
                        parkDetail = "queued=\(queued.count) \(parkDetail) "
                            + "(downloads limit 1; the other torrent is active)"
                        break
                    }
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    parkWaited += 0.15
                }
                report(scenario, "queue-limits-enforced", passed: parkOK,
                       detail: "want exactly one .queued of two; \(parkDetail) "
                         + "waitedS=\(seconds(parkWaited))")
                ok = ok && parkOK

                // Raising the limit re-runs libtorrent's queue manager, so
                // the queued torrent starts with no user action.
                await queueEngine.setQueueLimits(
                    QueueLimits(maxActiveDownloads: 2, maxActiveSeeds: 4))
                var promoteWaited = 0.0
                var promoteOK = false
                var promoteDetail = "timeout"
                while promoteWaited < 5.0 {
                    var allClear = true
                    var states: [String] = []
                    for id in queueIDs {
                        if let torrent = await queueEngine.torrent(id: id),
                           let status = try? await torrent.status() {
                            states.append("\(stateName(status.state))")
                            if status.state == .queued { allClear = false }
                        } else {
                            allClear = false
                        }
                    }
                    promoteDetail = "states=[\(states.joined(separator: " "))]"
                    if allClear {
                        promoteOK = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    promoteWaited += 0.15
                }
                report(scenario, "queue-limits-promoted", passed: promoteOK,
                       detail: "want zero .queued after limit raised to 2; "
                         + "\(promoteDetail) waitedS=\(seconds(promoteWaited))")
                ok = ok && promoteOK

                // libtorrent 2.x has no `force_start` handle method; the
                // app's forceStart composes setAutoManage(false) THEN
                // resume(). The manager's recalculation only considers
                // auto-managed torrents, so a forced-out torrent cannot be
                // re-paused.
                await queueEngine.setQueueLimits(
                    QueueLimits(maxActiveDownloads: 1, maxActiveSeeds: 4))
                var reparkWaited = 0.0
                var reparkedID: TorrentID?
                var reparkDetail = "timeout"
                while reparkWaited < 5.0 {
                    var queued: [TorrentID] = []
                    var states: [String] = []
                    for id in queueIDs {
                        if let torrent = await queueEngine.torrent(id: id),
                           let status = try? await torrent.status() {
                            states.append("\(stateName(status.state))")
                            if status.state == .queued { queued.append(id) }
                        }
                    }
                    reparkDetail = "states=[\(states.joined(separator: " "))]"
                    if queued.count == 1 {
                        reparkedID = queued[0]
                        break
                    }
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    reparkWaited += 0.15
                }
                var forceWaited = 0.0
                var forceOK = false
                var forceDetail = "re-park failed (want one .queued): \(reparkDetail)"
                if let forcedID = reparkedID,
                   let forced = await queueEngine.torrent(id: forcedID) {
                    // Auto-manage OFF first: the manager's recalculation
                    // (fired by the auto_managed change itself) must see
                    // the torrent out of its lists before resume un-pauses.
                    try await forced.setAutoManage(false)
                    try await forced.resume()
                    while forceWaited < 5.0 {
                        if let status = try? await forced.status() {
                            forceDetail = "state=\(stateName(status.state)) "
                                + "autoManaged=\(status.autoManaged)"
                            if status.state != .queued && !status.autoManaged {
                                forceOK = true
                                break
                            }
                        }
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        forceWaited += 0.15
                    }
                    // The 2 s window proves the manager cannot re-pause it:
                    // the only other auto-managed downloader is one (the
                    // limit), so nothing else gets paused either.
                    if forceOK {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        if let status = try? await forced.status(),
                           status.state == .queued || status.autoManaged {
                            forceOK = false
                            forceDetail = "STABILITY FAILED after 2s: "
                                + "state=\(stateName(status.state)) "
                                + "autoManaged=\(status.autoManaged)"
                        }
                    }
                }
                report(scenario, "queue-limits-force-start", passed: forceOK,
                       detail: "want the .queued torrent running with "
                         + "autoManaged=false, stable over 2s; \(forceDetail) "
                         + "waitedS=\(seconds(forceWaited))")
                ok = ok && forceOK

                // libtorrent's queue_position_top is queue_position_set(0)
                // (verified in the vendored 2.1.3 source); positions are
                // 0-based and the only negative reported is -1 = not in
                // the queue. This proves reordering takes effect at
                // the limit: the manager hands slots out
                // smallest-position-first, so it must promote the MOVED
                // torrent, not the control.
                let partproof2ID = try await queueEngine.addTorrent(
                    data: partproofTorrentData(name: "partproof2.bin"),
                    options: TorrentAddOptions(savePath: queueSave))
                let partproof3ID = try await queueEngine.addTorrent(
                    data: partproofTorrentData(name: "partproof3.bin"),
                    options: TorrentAddOptions(savePath: queueSave))
                let topIDs = queueIDs + [partproof2ID, partproof3ID]

                // Park: exactly two .queued — the third auto-managed
                // candidate holds the one slot; (e)'s forced torrent is out
                // of the manager's lists and never queues. The fresh
                // torrents check serially but find nothing on empty disk.
                var topParkWaited = 0.0
                var queuedIDs: [TorrentID] = []
                var topParkDetail = "timeout"
                while topParkWaited < 5.0 {
                    var queued: [TorrentID] = []
                    var states: [String] = []
                    for id in topIDs {
                        if let torrent = await queueEngine.torrent(id: id),
                           let status = try? await torrent.status() {
                            states.append("\(stateName(status.state))")
                            if status.state == .queued { queued.append(id) }
                        }
                    }
                    topParkDetail = "states=[\(states.joined(separator: " "))]"
                    if queued.count == 2 {
                        queuedIDs = queued
                        break
                    }
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    topParkWaited += 0.15
                }

                var topOK = false
                var topDetail = "park failed (want two .queued): \(topParkDetail)"
                if queuedIDs.count == 2,
                   let ta = await queueEngine.torrent(id: queuedIDs[0]),
                   let tb = await queueEngine.torrent(id: queuedIDs[1]),
                   let sa = try? await ta.status(),
                   let sb = try? await tb.status() {
                    let moverID: TorrentID
                    let mover: any Torrent
                    let control: any Torrent
                    let moverPos: Int
                    let controlPos: Int
                    if sa.queuePosition >= sb.queuePosition {
                        moverID = queuedIDs[0]; mover = ta; control = tb
                        moverPos = sa.queuePosition
                        controlPos = sb.queuePosition
                    } else {
                        moverID = queuedIDs[1]; mover = tb; control = ta
                        moverPos = sb.queuePosition
                        controlPos = sa.queuePosition
                    }

                    // The handle call is async inside libtorrent (async_call),
                    // hence the polls.
                    try await mover.moveQueuePosition(.top)

                    var reorderWaited = 0.0
                    var moverPosNow = moverPos
                    var controlPosNow = controlPos
                    while reorderWaited < 5.0 {
                        if let sm = try? await mover.status(),
                           let sc = try? await control.status() {
                            moverPosNow = sm.queuePosition
                            controlPosNow = sc.queuePosition
                            if moverPosNow < controlPosNow { break }
                        }
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        reorderWaited += 0.15
                    }
                    let reorderOK = moverPosNow < controlPosNow

                    // The freed slot must go to the MOVER, not merely "some
                    // torrent": remove the active auto-managed slot-holder
                    // (the control is .queued and the forced torrent is not
                    // auto-managed — neither can match), and the manager
                    // must promote the mover while the control stays queued.
                    var activeID: TorrentID?
                    for id in topIDs where id != moverID {
                        if let t = await queueEngine.torrent(id: id),
                           let s = try? await t.status(),
                           s.autoManaged, s.state != .queued {
                            activeID = id
                            break
                        }
                    }
                    var promoteOK = false
                    var promoteDetail = "no active auto-managed slot-holder found"
                    if reorderOK, let activeID,
                       await queueEngine.torrent(id: activeID) != nil {
                        try await queueEngine.removeTorrent(
                            id: activeID, deleteFiles: false)
                        var promoteWaited = 0.0
                        while promoteWaited < 5.0 {
                            if let sm = try? await mover.status(),
                               let sc = try? await control.status() {
                                promoteDetail =
                                    "mover=\(stateName(sm.state))@\(sm.queuePosition) "
                                    + "control=\(stateName(sc.state))@\(sc.queuePosition) "
                                    + "removed=\(activeID)"
                                if sm.state != .queued && sc.state == .queued {
                                    promoteOK = true
                                    break
                                }
                            }
                            try? await Task.sleep(nanoseconds: 150_000_000)
                            promoteWaited += 0.15
                        }
                    }
                    topOK = reorderOK && promoteOK
                    topDetail = "moverPos \(moverPos)->\(moverPosNow) "
                        + "controlPos \(controlPos)->\(controlPosNow) "
                        + "reorderOK=\(reorderOK); \(promoteDetail) "
                        + "waitedS=\(seconds(topParkWaited))"
                }
                report(scenario, "queue-position-top", passed: topOK,
                       detail: "want the deeper .queued torrent moved to the "
                         + "front (position 0) and promoted when the slot "
                         + "frees, control stays queued; \(topDetail)")
                ok = ok && topOK

                await queueEngine.stop()
                queueOutcome.value = ok
            } catch {
                report(scenario, "queue-limits", passed: false, detail: "error: \(error)")
            }
        }
        queueSemaphore.wait()

        return versionOK && capsOK && lifecycleOK.value && queueOutcome.value
    }

    /// `addremove`: magnet add, file add, and remove end to end through
    /// the real bridge. Nothing here asserts peers, trackers, or progress
    /// — the adds work offline and those facts depend on the network.
    /// The ".part" naming legs run on a hand-built local torrent (no
    /// fixture, no network). The fixture directory arrives via
    /// LT_FIXTURE_DIR from scripts/run-selftest.sh (the app bundle
    /// deliberately contains no test fixtures).
    static func addremoveScenario(_ scenario: String) -> Bool {
        let expectedMagnetID = "f6a86eee64d65f3f970f22f64e584dfbf3a76d84"
        let alpineMagnet = "magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84&dn=alpine-standard-3.24.1-x86_64.iso"

        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("test1.torrent")

        let engine = LibTorrentEngine()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-addremove-\(UUID().uuidString)", isDirectory: true)

        // Same semaphore bridge as `session`: the Task runs on the
        // cooperative pool, not the blocked main thread. The outcome rides
        // a SyncFlag (no mutable locals captured by the escaping closure).
        let outcome = SyncFlag()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            defer { semaphore.signal() }
            var ok = true
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let settings = SessionSettings(savePath: tempDir, resumeDirectory: tempDir)
                try await engine.start(settings: settings)
                let options = TorrentAddOptions(savePath: tempDir)

                let magnetID = try await engine.addMagnet(link: alpineMagnet, options: options)
                let magnetIDOK = magnetID.lowercased() == expectedMagnetID
                let magnetVisible = await engine.torrent(id: magnetID) != nil
                let countAfterMagnetAdd = await engine.torrents().count
                let magnetOK = magnetIDOK && magnetVisible && countAfterMagnetAdd == 1
                report(scenario, "magnet-add", passed: magnetOK,
                       detail: "id=\(magnetID) expected=\(expectedMagnetID) "
                             + "visible=\(magnetVisible) count=\(countAfterMagnetAdd)")
                ok = ok && magnetOK

                try await engine.removeTorrent(id: magnetID, deleteFiles: false)
                let countAfterMagnetRemove = await engine.torrents().count

                // The per-add save path is a DISTINCT subdirectory of the
                // session's, so the echo assertion cannot be satisfied by
                // the session default.
                let fileSaveDir = tempDir.appendingPathComponent(
                    "file-add", isDirectory: true)
                try FileManager.default.createDirectory(
                    at: fileSaveDir, withIntermediateDirectories: true)
                let torrentData = try Data(contentsOf: fixtureURL)
                let fileID = try await engine.addTorrent(
                    data: torrentData,
                    options: TorrentAddOptions(savePath: fileSaveDir))
                let fileVisible = await engine.torrent(id: fileID) != nil

                // Accepted only with name + totalSize>0 + wantedSize>0 —
                // wantedSize>0 is what makes the progress==0.0 assertion
                // non-vacuous.
                var status: TorrentStatus?
                var pollError = "none"
                var waited = 0.0
                while waited < 5 {
                    if let torrent = await engine.torrent(id: fileID) {
                        do {
                            let candidate = try await torrent.status()
                            if !candidate.name.isEmpty, candidate.totalSize > 0,
                               candidate.wantedSize > 0 {
                                status = candidate
                                break
                            }
                        } catch {
                            pollError = "\(error)"
                        }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }

                let countAfterFileAdd = await engine.torrents().count
                let nameOK = status?.name == "test1"
                let sizesOK = (status?.totalSize ?? 0) > 0
                    && (status?.wantedSize ?? 0) > 0
                let progressOK = status?.progress == 0.0
                // A torrent added WITHOUT TorrentAddOptions.paused must
                // never come back as .paused: a fresh torrent is paused at
                // the flag level but auto-managed, which maps to .queued —
                // .paused requires paused && !autoManaged.
                let stateOK = status?.state != nil && status?.state != .paused
                let expectedEcho = normalizedSavePath(fileSaveDir)
                let observedEcho = status.map { normalizedSavePath($0.savePath) }
                let savePathOK = observedEcho == expectedEcho
                let fileOK = fileVisible && nameOK && sizesOK && progressOK
                    && stateOK && savePathOK && countAfterFileAdd == 1
                let observedState = status.map { stateName($0.state) } ?? "<none>"
                let observedProgress = status.map { String($0.progress) } ?? "<none>"
                report(scenario, "file-add", passed: fileOK,
                       detail: "id=\(fileID) visible=\(fileVisible) "
                             + "count=\(countAfterFileAdd) expected=1 "
                             + "name=[\(status?.name ?? "<none>")] expected=[test1] "
                             + "total=\(status?.totalSize ?? -1) "
                             + "wanted=\(status?.wantedSize ?? -1) want >0/>0 "
                             + "hasMetadata=\(status?.hasMetadata ?? false) "
                             + "progress=[\(observedProgress)] expected=[0.0] "
                             + "state=[\(observedState)] want != paused "
                             + "savePath=[\(observedEcho ?? "<none>")] "
                             + "expected=[\(expectedEcho)] (per-add "
                             + "options.savePath, distinct from the session "
                             + "default) waitedS=\(seconds(waited))"
                             + (status == nil ? " lastError=[\(pollError)]" : ""))
                ok = ok && fileOK

                // The vendored libtorrent clears the availability vector
                // when there is no piece picker, so the result length is
                // either 0 or exactly the piece count; values are peer
                // counts, never negative.
                var availabilityOK = false
                var availabilityDetail = "torrent-handle-missing"
                if let availabilityTorrent = await engine.torrent(id: fileID) {
                    do {
                        let pieces = try await availabilityTorrent.pieceStatus()
                        let availability = try await availabilityTorrent.pieceAvailability()
                        let countOK = availability.count == 0
                            || availability.count == pieces.pieceCount
                        let valuesOK = availability.allSatisfy { $0 >= 0 }
                        availabilityOK = countOK && valuesOK
                        availabilityDetail =
                            "count=\(availability.count) pieces=\(pieces.pieceCount) "
                            + "want count==0 or ==pieces; all values >= 0: \(valuesOK)"
                    } catch {
                        availabilityDetail = "error=\(error)"
                    }
                }
                report(scenario, "piece-availability", passed: availabilityOK,
                       detail: availabilityDetail)
                ok = ok && availabilityOK

                // The layout files are created in the torrent's own save
                // dir AFTER the status assertions (so nothing the torrent
                // does can perturb the progress/state windows), and
                // re-checked after a 1 s stability window (a
                // wrongly-triggered async delete would land there).
                let keptFiles: [(String, Int)] = [
                    ("test1/a", 51200), ("test1/b", 18),
                    ("test1/c", 19), ("test1/d", 53248),
                ]
                for (rel, size) in keptFiles {
                    let url = fileSaveDir.appendingPathComponent(rel)
                    try FileManager.default.createDirectory(
                        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(repeating: 0x41, count: size).write(to: url)
                }

                try await engine.removeTorrent(id: fileID, deleteFiles: false)
                let countAfterFileRemove = await engine.torrents().count

                try? await Task.sleep(nanoseconds: 1_000_000_000)
                var keepProblems: [String] = []
                var keepLabels: [String] = []
                for (rel, size) in keptFiles {
                    let url = fileSaveDir.appendingPathComponent(rel)
                    let label = existenceLabel(url)
                    keepLabels.append("\(rel)=\(label)")
                    let actual = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                    if actual != size {
                        keepProblems.append("\(rel)=[\(label)] want \(size)B")
                    }
                }
                let keepOK = keepProblems.isEmpty
                report(scenario, "remove-keeps-files", passed: keepOK,
                       detail: "id=\(fileID) removeFlag=deleteFiles:false "
                             + "files=[\(keepLabels.joined(separator: " "))] "
                             + "want all present at exact fixture sizes after 1s "
                             + "stability"
                             + (keepOK ? ""
                                : " problems=[\(keepProblems.joined(separator: "; "))] "))
                ok = ok && keepOK

                let removeOK = countAfterMagnetRemove == 0 && countAfterFileRemove == 0
                report(scenario, "remove", passed: removeOK,
                       detail: "magnet-remove count=\(countAfterMagnetRemove) "
                             + "file-remove count=\(countAfterFileRemove)")
                ok = ok && removeOK

                // ".part" naming: proves on the real engine that
                // rename_file moves the file on disk, the engine's alert-loop
                // pass applies it, remove-with-data deletes the ".part" name
                // (storage deletes through the rename layer —
                // pread_storage.cpp:361), and completion renames back.
                // Deterministic and offline: hand-built single-file v1
                // torrent, 32768 zero bytes, one piece.
                let partDir = tempDir.appendingPathComponent(
                    "part-naming", isDirectory: true)
                try FileManager.default.createDirectory(
                    at: partDir, withIntermediateDirectories: true)
                let partproofCanonical = partDir.appendingPathComponent("partproof.bin")
                let partproofPartial = partDir.appendingPathComponent("partproof.bin.part")
                let partproofContent = Data(repeating: 0x00, count: 32768)
                let partproofData = partproofTorrentData()

                // -- part-apply ------------------------------------------------
                try partproofContent.write(to: partproofCanonical)
                let partproofID = try await engine.addTorrent(
                    data: partproofData,
                    options: TorrentAddOptions(savePath: partDir, paused: true))
                var applyWaited = 0.0
                while applyWaited < 4,
                      !Self.diskFileExists(partproofPartial) || Self.diskFileExists(partproofCanonical) {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    applyWaited += 0.1
                }
                let applyOK = Self.diskFileExists(partproofPartial)
                    && !Self.diskFileExists(partproofCanonical)
                report(scenario, "part-apply", passed: applyOK,
                       detail: "id=\(partproofID) paused-add; on-disk "
                             + "partproof.bin.part=\(existenceLabel(partproofPartial)) "
                             + "partproof.bin=\(existenceLabel(partproofCanonical)) "
                             + "want partial present + canonical gone "
                             + "waitedS=\(seconds(applyWaited))")
                ok = ok && applyOK

                // -- part-remove-deletes ----------------------------------------
                try await engine.removeTorrent(id: partproofID, deleteFiles: true)
                var deleteWaited = 0.0
                while deleteWaited < 3, Self.diskFileExists(partproofPartial) {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    deleteWaited += 0.1
                }
                // Stability window: a wrongly-triggered or late delete lands
                // inside it, so the verdict already includes it.
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let deleteOK = !Self.diskFileExists(partproofPartial)
                    && !Self.diskFileExists(partproofCanonical)
                report(scenario, "part-remove-deletes", passed: deleteOK,
                       detail: "removeFlag=deleteFiles:true while file is .part; "
                             + "partproof.bin.part=\(existenceLabel(partproofPartial)) "
                             + "partproof.bin=\(existenceLabel(partproofCanonical)) "
                             + "want both gone after 1s stability "
                             + "waitedS=\(seconds(deleteWaited))")
                ok = ok && deleteOK

                // -- part-complete ---------------------------------------------
                try partproofContent.write(to: partproofCanonical)
                let partproofID2 = try await engine.addTorrent(
                    data: partproofData,
                    options: TorrentAddOptions(savePath: partDir, paused: true))
                var reapplyWaited = 0.0
                while reapplyWaited < 4, !Self.diskFileExists(partproofPartial) {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    reapplyWaited += 0.1
                }
                let reapplied = Self.diskFileExists(partproofPartial)
                // libtorrent checks THROUGH the rename layer (the renamed
                // name is what disk jobs resolve), finds the valid data,
                // and the engine's pass renames back.
                if let partproofTorrent = await engine.torrent(id: partproofID2) {
                    try await partproofTorrent.resume()
                }
                var completeWaited = 0.0
                while completeWaited < 6,
                      !Self.diskFileExists(partproofCanonical)
                      || Self.diskFileExists(partproofPartial) {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    completeWaited += 0.1
                }
                let completeSizeOK = (try? partproofCanonical
                    .resourceValues(forKeys: [.fileSizeKey]))?.fileSize == 32768
                let completeOK = reapplied
                    && Self.diskFileExists(partproofCanonical)
                    && !Self.diskFileExists(partproofPartial)
                    && completeSizeOK
                report(scenario, "part-complete", passed: completeOK,
                       detail: "id=\(partproofID2) reapplied=\(reapplied) "
                             + "then resume + check-through-rename-layer; on-disk "
                             + "partproof.bin=\(existenceLabel(partproofCanonical)) "
                             + "size=\((try? partproofCanonical.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(String.init) ?? "nil") "
                             + "want 32768; partproof.bin.part=\(existenceLabel(partproofPartial)) "
                             + "want gone; waitedS=\(seconds(completeWaited))")
                ok = ok && completeOK

                try await engine.removeTorrent(id: partproofID2, deleteFiles: false)

                await engine.stop()
            } catch {
                report(scenario, "execution", passed: false, detail: "error: \(error)")
                ok = false
            }
            outcome.value = ok
        }
        semaphore.wait()
        return outcome.value
    }

    /// `alerts`: the event loop actually DELIVERS events — a matching
    /// `EngineEvent.torrentAdded` must arrive within 10 s, recorded on the
    /// main thread. Not vacuous: it waits for a real event from the
    /// 200 ms alert-popping loop (the deterministic alert is the add-time
    /// one — `add_torrent_alert` is "always posted"). Unlike the other
    /// scenarios this must NOT park the main thread: @MainActor delivery
    /// needs the main dispatch queue serviced.
    static func alertsScenario(_ scenario: String) -> Bool {
        let expectedMagnetID = "f6a86eee64d65f3f970f22f64e584dfbf3a76d84"
        let alpineMagnet = "magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84&dn=alpine-standard-3.24.1-x86_64.iso"

        let engine = LibTorrentEngine()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-alerts-\(UUID().uuidString)", isDirectory: true)

        let addedEvent = SyncFlag()
        let deliveredOnMain = SyncFlag()
        let scenarioFinished = SyncFlag()
        let outcome = SyncFlag()

        Task {
            defer { scenarioFinished.value = true }
            var ok = true
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let settings = SessionSettings(savePath: tempDir, resumeDirectory: tempDir)
                try await engine.start(settings: settings)

                await engine.setEventHandler { event in
                    if case .torrentAdded(let id) = event,
                       id.lowercased() == expectedMagnetID {
                        addedEvent.value = true
                        // Recorded HERE: Thread.current is unavailable from
                        // asynchronous contexts, so this is the only place
                        // the delivering thread can be observed.
                        deliveredOnMain.value = Thread.isMainThread
                    }
                }

                let magnetID = try await engine.addMagnet(
                    link: alpineMagnet, options: TorrentAddOptions(savePath: tempDir))

                // Task.sleep never blocks a thread, so the main thread
                // stays free to service @MainActor delivery.
                var waited = 0.0
                while !addedEvent.value, waited < 10 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }

                let gotEvent = addedEvent.value
                report(scenario, "added-event", passed: gotEvent,
                       detail: "id=\(magnetID) expected=\(expectedMagnetID) "
                             + "delivered=\(gotEvent) waitedS="
                             + String(format: "%.1f", waited))
                ok = ok && gotEvent

                let onMain = deliveredOnMain.value
                // dispatch_get_main_queue() is DISPATCH_SWIFT_UNAVAILABLE on
                // this SDK and dispatch_get_current_queue() is deprecated
                // with docs warning it is not a valid main-thread test —
                // Thread.isMainThread is the check the SDK points at
                // instead.
                report(scenario, "main-thread", passed: onMain,
                       detail: "isMainThread=\(onMain)")
                ok = ok && onMain

                await engine.stop()
            } catch {
                report(scenario, "execution", passed: false, detail: "error: \(error)")
                ok = false
            }
            outcome.value = ok
        }

        // The 15 s bound stays under the harness's 20 s watchdog so this
        // scenario reports its own failure instead of racing the SIGTERM.
        if !waitForMainActorFlag(scenarioFinished, timeout: 15) {
            report(scenario, "execution", passed: false,
                   detail: "scenario did not finish within 15s")
        }
        return outcome.value
    }

    /// `resume`: fastresume blobs round-trip through the alert loop, a
    /// re-add genuinely CONSUMES the blob, and session state persists
    /// across an engine restart — torrents are NOT auto-re-added (they
    /// are not part of libtorrent's session_params state). The
    /// saveResumeData() completion arrives on the engine's serial queue,
    /// never the caller's thread, so the DispatchSemaphore bridge is used
    /// as in `session`/`addremove`.
    static func resumeScenario(_ scenario: String) -> Bool {
        let expectedName = "test1"
        // write_resume_data emits "name" whenever the torrent has
        // metadata, so this fragment is deterministic ("test1" is 5 bytes).
        let nameFragment = "4:name5:test1"
        // Emitted exactly when the torrent has non-default file priorities
        // — which this scenario seeds by deselecting file 0 before the
        // request, proving the blob carries resume STATE, not just metadata.
        let priorityKeyFragment = "file_priority"
        // -saveResumeData passes torrent_handle::save_info_dict, so a blob
        // from a torrent with metadata carries the info dict ("4:infod").
        // This is what makes a magnet restore self-contained: the re-add
        // gets a piece count to anchor the saved have_pieces to.
        let infoDictFragment = "4:infod"

        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("test1.torrent")

        let engine = LibTorrentEngine()
        // Separate temp dirs: the resume directory must contain only what
        // the implementation wrote, so an unrelated file cannot satisfy
        // check (3).
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-resume-save-\(UUID().uuidString)", isDirectory: true)
        let resumeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-resume-state-\(UUID().uuidString)", isDirectory: true)

        let outcome = SyncFlag()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            defer { semaphore.signal() }
            var ok = true
            var blob = Data()
            var torrentID = ""
            // Compared in check (2) as the blob-consumption discriminator.
            var deselectedPriorities: [FilePriority] = []
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let settings = SessionSettings(savePath: tempDir, resumeDirectory: resumeDir)
                try await engine.start(settings: settings)
                let torrentData = try Data(contentsOf: fixtureURL)
                torrentID = try await engine.addTorrent(
                    data: torrentData, options: TorrentAddOptions(savePath: tempDir))
                guard let torrent = await engine.torrent(id: torrentID) else {
                    report(scenario, "execution", passed: false, detail: "torrent not visible")
                    ok = false
                    await engine.stop()
                    outcome.value = ok
                    return
                }

                // ---- (1) blob-nonempty -------------------------------------------
                do {
                    var waited = 0.0
                    while waited < 5 {
                        let status = try await torrent.status()
                        if status.name == expectedName, status.totalSize > 0 { break }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        waited += 0.1
                    }

                    // files() reports CURRENT names (LTFile.currentName),
                    // so the ".part" suffix is observable at the engine
                    // level even though nothing is on disk.
                    var partWaited = 0.0
                    var partNames: [TorrentFile] = []
                    while partWaited < 4 {
                        partNames = (try? await torrent.files()) ?? []
                        if !partNames.isEmpty,
                           partNames.allSatisfy({ $0.name.hasSuffix(".part") }) { break }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        partWaited += 0.1
                    }
                    let filesPartOK = !partNames.isEmpty
                        && partNames.allSatisfy({ $0.name.hasSuffix(".part") })

                    // Deselect file 0 to seed the resume state. The fixture
                    // is multi-file, so the guard is "non-empty and all
                    // .normal" rather than a specific count.
                    let baseline = try await torrent.filePriorities()
                    guard !baseline.isEmpty, baseline.allSatisfy({ $0 == .normal }) else {
                        let baselineText = baseline
                            .map { $0 == .notDownloaded ? "notDownloaded" : "normal" }
                            .joined(separator: ",")
                        report(scenario, "blob-nonempty", passed: false,
                               detail: "id=\(torrentID) baseline priorities unexpected: [\(baselineText)]")
                        ok = false
                        await engine.stop()
                        outcome.value = ok
                        return
                    }
                    try await torrent.setFileSelection(indices: [0], enabled: false)
                    var deselected = baseline
                    deselected[0] = .notDownloaded
                    deselectedPriorities = deselected
                    var waited2 = 0.0
                    while waited2 < 4 {
                        if let now = try? await torrent.filePriorities(), now == deselected {
                            break
                        }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        waited2 += 0.1
                    }

                    blob = try await torrent.saveResumeData()
                    let text = String(decoding: blob, as: UTF8.self)
                    let hasName = text.contains(nameFragment)
                    let hasPriority = text.contains(priorityKeyFragment)
                    let hasInfoDict = text.contains(infoDictFragment)
                    let blobOK = !blob.isEmpty && hasName && hasPriority && hasInfoDict
                    let waitText = seconds(waited) + "+" + seconds(waited2)
                    report(scenario, "blob-nonempty", passed: blobOK,
                           detail: "id=\(torrentID) bytes=\(blob.count) "
                                 + "nameFragment(\(nameFragment))=\(hasName) "
                                 + "priorityFragment(\(priorityKeyFragment))=\(hasPriority) "
                                 + "infoDictFragment(\(infoDictFragment))=\(hasInfoDict) "
                                 + "waitedS=\(waitText)")
                    ok = ok && blobOK

                    // write_resume_data.cpp exports the engine's renames
                    // under "mapped_files" (lines 204-214); on re-add
                    // libtorrent imports them and resolves hash-check names
                    // THROUGH them, so a ".part" file on disk still matches
                    // its resume data.
                    let hasMappedFiles = text.contains("mapped_files")
                    let hasPartName = text.contains(".part")
                    let partBlobOK = hasMappedFiles && hasPartName && filesPartOK
                    let partNamesText = partNames.map { $0.name }.joined(separator: ",")
                    report(scenario, "part-names-in-blob", passed: partBlobOK,
                           detail: "id=\(torrentID) filesCurrentNames=[\(partNamesText)] "
                                 + "allSuffixPart=\(filesPartOK) "
                                 + "mapped_filesKey=\(hasMappedFiles) "
                                 + "partSuffix=\(hasPartName) "
                                 + "want all: the engine's .part renames are visible "
                                 + "via files() and persist through resume data "
                                 + "(write_resume_data.cpp:204) waitedS="
                                 + seconds(partWaited))
                    ok = ok && partBlobOK
                } catch {
                    report(scenario, "blob-nonempty", passed: false,
                           detail: "id=\(torrentID) threw: \(error)")
                    ok = false
                }

                // ---- (2) readd-with-blob ------------------------------------------
                do {
                    try await engine.removeTorrent(id: torrentID, deleteFiles: false)
                    let readdID = try await engine.addTorrent(
                        data: torrentData,
                        options: TorrentAddOptions(savePath: tempDir, resumeData: blob))
                    let idOK = readdID.lowercased() == torrentID.lowercased()

                    var status: TorrentStatus?
                    var waited = 0.0
                    while waited < 5 {
                        if let s = try? await engine.torrent(id: readdID)?.status(),
                           s.name == expectedName, s.hasMetadata {
                            status = s
                            break
                        }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        waited += 0.1
                    }
                    let metadataOK = status != nil

                    var pieceCount = 0
                    var waited2 = 0.0
                    if let readded = await engine.torrent(id: readdID) {
                        while waited2 < 4 {
                            if let pieces = try? await readded.pieceStatus(),
                               pieces.pieceCount > 0 {
                                pieceCount = pieces.pieceCount
                                break
                            }
                            try? await Task.sleep(nanoseconds: 100_000_000)
                            waited2 += 0.1
                        }
                    }
                    let pieceOK = pieceCount > 0

                    // BLOB-CONSUMPTION DISCRIMINATOR: with the blob, file 0
                    // comes back deselected; a re-add that ignored the blob
                    // reads all-default priority here. The metadata checks
                    // above cannot tell the two apart — the fixture carries
                    // its own metadata.
                    var priorities: [FilePriority] = []
                    var waited3 = 0.0
                    if let readded = await engine.torrent(id: readdID) {
                        while waited3 < 4 {
                            if let now = try? await readded.filePriorities(),
                               !deselectedPriorities.isEmpty, now == deselectedPriorities {
                                priorities = now
                                break
                            }
                            try? await Task.sleep(nanoseconds: 100_000_000)
                            waited3 += 0.1
                        }
                        if priorities.isEmpty {
                            priorities = (try? await readded.filePriorities()) ?? []
                        }
                    }
                    let consumedOK = !deselectedPriorities.isEmpty
                        && priorities == deselectedPriorities

                    let passed = idOK && metadataOK && pieceOK && consumedOK
                    // Swift cannot nest one string interpolation inside
                    // another, so this is built outside it.
                    let priorityText = priorities
                        .map { $0 == .notDownloaded ? "notDownloaded" : "normal" }
                        .joined(separator: ",")
                    let expectedText = deselectedPriorities
                        .map { $0 == .notDownloaded ? "notDownloaded" : "normal" }
                        .joined(separator: ",")
                    let waitText = seconds(waited) + "+" + seconds(waited2)
                        + "+" + seconds(waited3)
                    report(scenario, "readd-with-blob", passed: passed,
                           detail: "id=\(readdID) idMatchesOriginal=\(idOK) "
                                 + "name=\(status?.name ?? "<none>") "
                                 + "hasMetadata=\(status?.hasMetadata ?? false) "
                                 + "pieceCount=\(pieceCount) blobBytes=\(blob.count) "
                                 + "priorities=[\(priorityText)] expected=[\(expectedText)] "
                                 + "waitedS=\(waitText)")
                    ok = ok && passed
                } catch {
                    report(scenario, "readd-with-blob", passed: false,
                           detail: "id=\(torrentID) threw: \(error) blobBytes=\(blob.count)")
                    ok = false
                }

                // ---- (3) session-state-written ------------------------------------
                await engine.stop()
                let stateURL = resumeDir.appendingPathComponent(
                    LibTorrentEngine.sessionStateFileName)
                let blobFileName = LibTorrentEngine.resumeBlobFileName(id: torrentID)
                let blobURL = resumeDir.appendingPathComponent(blobFileName)
                let stateData = (try? Data(contentsOf: stateURL)) ?? Data()
                let blobFileData = (try? Data(contentsOf: blobURL)) ?? Data()
                let stateText = String(decoding: stateData, as: UTF8.self)
                // A bencoded dict carrying settings + DHT state proves this
                // is the file the implementation wrote, not an unrelated file.
                let isBencodeDict = stateText.hasPrefix("d")
                let hasSettings = stateText.contains("settings")
                let hasDHTState = stateText.contains("dht state")
                let stateOK = stateData.count > 0 && isBencodeDict
                    && hasSettings && hasDHTState
                let blobFileOK = blobFileData.count > 0
                let passed = stateOK && blobFileOK
                report(scenario, "session-state-written", passed: passed,
                       detail: "state=\(LibTorrentEngine.sessionStateFileName) "
                             + "bytes=\(stateData.count) bencodeDict=\(isBencodeDict) "
                             + "hasSettings=\(hasSettings) hasDHTState=\(hasDHTState) "
                             + "blob=\(blobFileName) bytes=\(blobFileData.count)")
                ok = ok && passed

                // ---- (4) reload ---------------------------------------------------
                let engine2 = LibTorrentEngine()
                do {
                    try await engine2.start(settings: settings)
                    let count = await engine2.torrents().count
                    let reloadOK = count == 0
                    report(scenario, "reload", passed: reloadOK,
                           detail: "torrentCount=\(count) expected=0 "
                                 + "promise=session state restored, torrents NOT auto-re-added "
                                 + "(libtorrent: torrents are not part of the session_params "
                                 + "state); re-add input persisted as \(blobFileName)")
                    ok = ok && reloadOK
                    await engine2.stop()
                } catch {
                    report(scenario, "reload", passed: false,
                           detail: "fresh engine start threw: \(error)")
                    ok = false
                }
            } catch {
                report(scenario, "execution", passed: false, detail: "error: \(error)")
                ok = false
            }
            outcome.value = ok
        }
        semaphore.wait()
        return outcome.value
    }

    // MARK: - ".part" naming helpers

    static func diskFileExists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// A minimal single-file v1 `.torrent`: 32768 zero bytes, one piece,
    /// no announce key — deterministic and offline.
    ///
    /// `name` varies so the queue legs can build several distinct torrents:
    /// the name is part of the info dict, so a different name yields a
    /// different info-hash. The bencode length prefix is the name's UTF-8
    /// byte count. Bencode dict keys must be sorted ("piece length"
    /// precedes "pieces": space 0x20 sorts before 's').
    ///
    /// The piece hash is the SHA-1 of 32768 zero bytes, precomputed on
    /// this host.
    static func partproofTorrentData(name: String = "partproof.bin") -> Data {
        let sha1OfZeros: [UInt8] = [
            0x51, 0x88, 0x43, 0x18, 0x49, 0xb4, 0x61, 0x31, 0x52, 0xfd,
            0x7b, 0xdb, 0xa6, 0xa3, 0xff, 0x0a, 0x4f, 0xd6, 0x42, 0x4b,
        ]
        var out = Data((
            "d4:infod6:lengthi32768e4:name\(name.utf8.count):\(name)"
                + "12:piece lengthi32768e6:pieces20:").utf8)
        out.append(contentsOf: sha1OfZeros)
        out.append(Data("ee".utf8))
        return out
    }
}
