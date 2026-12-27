import Foundation

// sessionScenario, addremoveScenario, alertsScenario, resumeScenario — new
// scenarios of this functionality go here, and get registered in
// SelfTest.swift's registry.
//
// 2026-12-26 selftest trim: `statusScenario` and `limitsScenario` were
// retired. The `status` scenario's four snapshot facts (exact fixture name,
// positive total/wanted sizes, progress exactly 0.0, a non-.paused state)
// are folded into `addremove`'s file-add check; the `limits` scenario
// exercised the speed-limit / queue-position bridge surface, which the app
// layer never calls (no UI/Scripting usage) — its pause/resume real-engine
// leg stays proven by `scriptingeA` (AE stop/start) and `library`
// (pause + stop + restore; restructured by the 2026-12-27 pause/stop fix).
// (2026-12-27 note: the SESSION-level queue limits are no longer app-dead —
// the Settings window drives setQueueLimits — and their real-engine proof
// lives in `session`'s queue-limits legs; the per-torrent
// speed-limit/queue-position surface this header originally referred to is
// still app-dead.)
// One `limits` sub-fact is NOT re-pinned: bare pause() leaving auto_managed
// set — the engine-level fact is unchanged, but the APP's pause no longer
// relies on it (the 2026-12-27 fix made pause clear auto-manage first, so
// the state reads .paused; the call sequence is unit-pinned by
// testPauseAppliesSetAutoManageFalseThenPause and real-engine-proven by
// `library`'s pause-canary), and asserting libtorrent queuing internals
// runs against the trim's spirit.
// `deletefilesScenario` (SelfTestStorage.swift, deleted with the trim)
// was retired too: its delete-true-removes leg is `scriptingeA`'s
// delete-files check, and its delete-false-keeps leg is folded into
// `addremove` as `remove-keeps-files` (that leg restored by the trim's
// review — without it the flag-off real-engine leg was covered nowhere).

extension SelfTest {
    /// `session` (piece 2c, extended by 2d; extended AGAIN by the
    /// 2026-12-27 queue-management enhancement): the bridge chain works end
    /// to end — libtorrent's version is reachable through Swift -> Obj-C++ ->
    /// libtorrent and equals the pinned four-component string 2.1.3.0; the
    /// engine reports honest capabilities (exactly {dht, peerEncryptionMSEPE},
    /// and explicitly NOT httpsTrackers on the built-in-crypto build); and the
    /// engine lifecycle (start with a temp save path, then stop) runs cleanly
    /// through the real LTSession bridge.
    ///
    /// The queue-management legs (2026-12-27) prove the new engine surface
    /// against the REAL libtorrent, peer-independent by construction:
    ///  - `queue-limits-construction` — limits passed in SessionSettings
    ///    reach the APPLIED settings pack (read back through the engine's
    ///    `queueLimits()`, which reads libtorrent's live `get_settings()`);
    ///    the seeds member asserts the unlimited round-trip (nil in, -1
    ///    sentinel in libtorrent, nil out).
    ///  - `queue-limits-live` — `setQueueLimits` on a RUNNING session
    ///    changes the applied pack (polled read-back — the write is async
    ///    inside libtorrent).
    ///  - `queue-limits-enforced` — with active_downloads=1, two added
    ///    auto-managed torrents (test1 fixture + the hand-built partproof
    ///    torrent, neither with data on disk → both reach the downloading
    ///    queue) converge to EXACTLY ONE `.queued` (paused + auto-managed —
    ///    the queue manager's graceful pause) and one not: the limit is
    ///    HONORED, not just stored.
    ///  - `queue-limits-promoted` — raising the limit to 2 promotes the
    ///    queued torrent with NO user action (libtorrent's own auto manager
    ///    re-runs on the settings change) — the live re-evaluation the
    ///    idle-CPU attention gate relies on.
    ///
    /// Queue management is peer-independent (no peers, trackers, or
    /// metadata exchange are involved — checking-then-downloading needs
    /// neither), so these legs are deterministic locally. Timing: bounded
    /// polls (2 s / 5 s / 5 s ceilings — failure evidence only, never a
    /// pass risk; typical resolution < 0.5 s each).
    static func sessionScenario(_ scenario: String) -> Bool {
        let expectedVersion = "2.1.3.0"

        // Engine statics: version + capabilities (stateless bridge facts).
        let engine = LibTorrentEngine()

        let version = engine.engineInfo.versionString
        let versionOK = version == expectedVersion
        report(scenario, "version", passed: versionOK, detail: version)

        let caps = engine.capabilities
        // Exactly {dht, peerEncryptionMSEPE} — equality implies
        // httpsTrackers is absent (built-in crypto path, decisions.md).
        let expectedCaps: EngineCapabilities = [.dht, .peerEncryptionMSEPE]
        let capsOK = caps == expectedCaps
        report(scenario, "capabilities", passed: capsOK, detail: capabilityDetail(caps))

        // Lifecycle: start with a temp save path, then stop. The engine API is
        // async but scenarios are sync closures that terminate the process, so
        // bridge via a semaphore: the Task runs on the cooperative pool, not
        // the blocked main thread, so this cannot deadlock.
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

        // ---- Queue-management legs (2026-12-27 enhancement) ----------------
        // The enforcement legs need the test1 fixture (the partproof torrent
        // is hand-built, no fixture) — same LT_FIXTURE_DIR contract as
        // `addremove`/`library`.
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

                // (a) CONSTRUCTION: the SessionSettings limits reach the
                // applied pack. Distinctive values (2 downloads / unlimited
                // seeds) so a construction that dropped or swapped them
                // cannot pass; the seeds read-back asserts the unlimited
                // round-trip (nil → libtorrent's -1 sentinel → nil).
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

                // (b) LIVE: setQueueLimits on the running session changes
                // the applied pack. Polled — the write is an async_call
                // inside libtorrent (the same polling contract as the
                // global rate limits).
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

                // (c) ENFORCED: two auto-managed file torrents, neither with
                // data on disk (checking finds nothing → both reach the
                // downloading queue), against active_downloads=1. The queue
                // manager converges to exactly ONE .queued (paused +
                // auto-managed — its graceful pause) and one not. The
                // partproof torrent is the addremove scenario's hand-built
                // single-file torrent (no announce key); test1 is the
                // fixture — distinct info-hashes, no fixture collision.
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

                // (d) PROMOTED: raising the limit re-runs the queue manager
                // (libtorrent's registered apply handler) and the queued
                // torrent starts with NO user action — the live
                // re-evaluation. Bounded poll: neither torrent .queued.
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

                await queueEngine.stop()
                queueOutcome.value = ok
            } catch {
                report(scenario, "queue-limits", passed: false, detail: "error: \(error)")
            }
        }
        queueSemaphore.wait()

        return versionOK && capsOK && lifecycleOK.value && queueOutcome.value
    }

    /// `addremove` (piece 2e; extended by the 2026-12-26 selftest trim):
    /// adding and removing torrents works end to end through the real bridge
    /// — magnet add (no network needed for the add itself; the alpine
    /// fixture from plan.md step 5) returns the expected info-hash and is
    /// visible via the engine's torrent access; file add
    /// (test/fixtures/test1.torrent, libtorrent's own test fixture — no
    /// announce URL, so no tracker traffic) yields the fixture's exact name
    /// via the status snapshot; both removes leave the session empty. Per
    /// the real-torrent caveat (decisions.md / plan.md step 5), NOTHING here
    /// asserts peers, trackers, or download progress.
    ///
    /// The file-add check also carries the two retired scenarios' real-engine
    /// legs (2026-12-26 trim):
    ///  - the `status` scenario's snapshot facts — exact name "test1",
    ///    positive total AND wanted size (the wantedSize > 0 precondition is
    ///    what makes the progress assertion non-vacuous: mapStatus falls back
    ///    to progress 0.0 when the wanted size is unknown), progress exactly
    ///    0.0, and a state that is NOT .paused;
    ///  - the `savepath` scenario's engine-echo leg — `TorrentStatus.savePath`
    ///    echoes the PER-ADD `TorrentAddOptions.savePath`. The per-add path
    ///    here is a DISTINCT subdirectory of the session's save path, so the
    ///    assertion is discriminating: a bridge that dropped
    ///    options.savePath would echo the session default and fail. (The
    ///    provider/override LOGIC sides of `savepath` stay unit-proven —
    ///    TorrentListViewModelTests' provider tests.)
    ///
    /// The `remove-keeps-files` check carries a third retired scenario's
    /// real-engine leg (2026-12-26 trim; the leg itself restored by the
    /// trim's review — see the check's inline comment): the `deletefiles`
    /// scenario's `delete-false-keeps` check. Its sibling-files-intact
    /// sub-leg (deleting torrent A leaves torrent B's files in the shared
    /// save dir) was NOT reconstructed: per-torrent scoping is libtorrent's
    /// own delete_files behavior, id routing is unit-pinned
    /// (ScriptingCommandsTests / TorrentListViewModelTests), and a second
    /// file-owning torrent here would work against the trim.
    ///
    /// The fixture directory is passed by scripts/run-selftest.sh via
    /// LT_FIXTURE_DIR (the app bundle deliberately does not contain test
    /// fixtures).
    ///
    /// A later leg (2026-12-27, ".part" naming Enhancement) adds the
    /// REAL-engine proof of the partial-file feature — part-apply,
    /// part-remove-deletes and part-complete — on a hand-built local
    /// torrent (partproofTorrentData()), so it needs no fixture and no
    /// network; see the leg's inline comment.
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

        // Engine API is async but scenarios are sync closures that terminate
        // the process — same semaphore bridge as `session` above: the Task
        // runs on the cooperative pool, not the blocked main thread. The
        // outcome is recorded via SyncFlag (the file's established pattern:
        // no mutable locals captured by the escaping closure).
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

                // (1) Magnet add: id must equal the alpine info-hash
                // (case-insensitive), the torrent must be visible, count 1.
                let magnetID = try await engine.addMagnet(link: alpineMagnet, options: options)
                let magnetIDOK = magnetID.lowercased() == expectedMagnetID
                let magnetVisible = await engine.torrent(id: magnetID) != nil
                let countAfterMagnetAdd = await engine.torrents().count
                let magnetOK = magnetIDOK && magnetVisible && countAfterMagnetAdd == 1
                report(scenario, "magnet-add", passed: magnetOK,
                       detail: "id=\(magnetID) expected=\(expectedMagnetID) "
                             + "visible=\(magnetVisible) count=\(countAfterMagnetAdd)")
                ok = ok && magnetOK

                // Remove the magnet torrent; count must drop to 0.
                try await engine.removeTorrent(id: magnetID, deleteFiles: false)
                let countAfterMagnetRemove = await engine.torrents().count

                // (2) File add from Data + the status-snapshot facts + the
                // per-add save-path echo (see the doc comment for the two
                // retired scenarios this folds in). The per-add save path is
                // a DISTINCT subdirectory of the session's save path, so the
                // echo assertion cannot be satisfied by the session default.
                let fileSaveDir = tempDir.appendingPathComponent(
                    "file-add", isDirectory: true)
                try FileManager.default.createDirectory(
                    at: fileSaveDir, withIntermediateDirectories: true)
                let torrentData = try Data(contentsOf: fixtureURL)
                let fileID = try await engine.addTorrent(
                    data: torrentData,
                    options: TorrentAddOptions(savePath: fileSaveDir))
                let fileVisible = await engine.torrent(id: fileID) != nil

                // Bounded poll (the retired `status` scenario's pattern): immediately
                // after the add the snapshot may not yet carry
                // metadata-derived sizes. The snapshot is accepted only with
                // name + totalSize>0 + wantedSize>0 — the latter is the
                // non-vacuity precondition for the progress assertion.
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
                // A torrent added WITHOUT TorrentAddOptions.paused must never
                // come back as .paused (the user-paused case). The recorded
                // `status`-scenario analysis: a fresh torrent is paused at the
                // FLAG level (default_flags) but auto-managed, which maps to
                // .queued — .paused requires paused && !autoManaged, so
                // `state != .paused` holds deterministically across that
                // window and is non-vacuous (it proves the auto-managed flag
                // survived the bridge).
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

                // (2c) piece-availability leg (availability-grid redux,
                // 2026-12-26): the REAL-engine proof the FakeEngine doubles
                // cannot give — the vendored empty-vs-count semantics
                // (torrent.cpp piece_availability clears the vector when
                // there is no piece picker) and the bridge's NSData
                // marshaling. Deterministic by construction: the fixture
                // torrent HAS metadata by now (the poll above), so the
                // query must not throw; the result length is EITHER 0 (no
                // piece picker — complete/seeding, picker dropped, or seed
                // mode) OR exactly the piece count
                // pieceStatus() reports; values are peer counts, never
                // negative. No new scenario, no new wall-clock: one extra
                // pair of queries on a torrent this scenario already added.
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

                // (2b) keep-files leg — the retired `deletefiles` scenario's
                // `delete-false-keeps` check, folded in by the 2026-12-26
                // trim (2026-12-26 review fix: the trim had left this
                // real-engine leg covered NOWHERE — the unit tests pin the
                // flag pass-through only, up to and including
                // Bridge/LTSession.mm's conditional). The layout files are
                // created in the torrent's OWN save dir AFTER the status
                // assertions above (so nothing the torrent does can perturb
                // the progress==0.0 / state windows), the remove carries
                // deleteFiles: false, and the files must survive at their
                // exact fixture sizes after a 1 s stability window (the old
                // scenario's late-async-delete guard). This is the
                // data-safety leg of the GUI Remove / AE `remove` paths
                // end to end: flag-off branch + libtorrent's retention
                // semantics — integration XCTest cannot express it.
                let keptFiles: [(String, Int)] = [
                    // The test1 fixture's real layout paths + sizes (the
                    // same evidence table `scriptingeA` check 6 uses).
                    ("test1/a", 51200), ("test1/b", 18),
                    ("test1/c", 19), ("test1/d", 53248),
                ]
                for (rel, size) in keptFiles {
                    let url = fileSaveDir.appendingPathComponent(rel)
                    try FileManager.default.createDirectory(
                        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(repeating: 0x41, count: size).write(to: url)
                }

                // Remove the file torrent; count must drop to 0.
                try await engine.removeTorrent(id: fileID, deleteFiles: false)
                let countAfterFileRemove = await engine.torrents().count

                // 1 s stability window: a wrongly-triggered async delete
                // would land here (the old deletefiles scenario's guard).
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

                // (3) Both removals verified.
                let removeOK = countAfterMagnetRemove == 0 && countAfterFileRemove == 0
                report(scenario, "remove", passed: removeOK,
                       detail: "magnet-remove count=\(countAfterMagnetRemove) "
                             + "file-remove count=\(countAfterFileRemove)")
                ok = ok && removeOK

                // (4) ".part" partial-file naming leg (Enhancement,
                // 2026-12-27). The REAL-engine proof the FakeEngine doubles
                // and the XCTest pure-logic tests cannot give: that
                // torrent_handle::rename_file actually moves the file on
                // disk, that the engine's alert-loop pass applies it, that
                // remove-with-data deletes the ".part" name (libtorrent's
                // storage deletes through the rename layer — names(),
                // pread_storage.cpp:361), and that COMPLETION renames back.
                //
                // Deterministic and offline by construction: a hand-built
                // single-file v1 torrent (partproofTorrentData(), no announce
                // key — no tracker traffic, the test1 fixture's pattern) whose
                // one file's content is precomputable (32768 zero bytes, one
                // piece). Three sub-checks:
                //  - part-apply: the data file is written under its CANONICAL
                //    name and the torrent added PAUSED (no checking can race
                //    the rename); the engine's pass must physically rename it
                //    to "partproof.bin.part".
                //  - part-remove-deletes: remove with deleteFiles:true while
                //    the file is ".part" — the ".part" file must be deleted
                //    (the remove-with-data interaction audit, on disk).
                //  - part-complete: data rewritten, added paused (".part"
                //    again), then resumed — libtorrent checks through the
                //    rename layer, finds the valid data, goes seeding, and
                //    the engine's pass must rename it BACK to the canonical
                //    name at the exact fixture size.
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
                // Stability window (the keep-files leg's pattern) BEFORE the
                // report: a wrongly-triggered or LATE delete lands inside it,
                // so the reported verdict already includes it.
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
                // Resume: libtorrent checks THROUGH the rename layer (the
                // renamed name is what the disk jobs resolve), finds the
                // valid data, transitions to seeding, and the engine's
                // state-triggered pass renames back.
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

                // Leave the session empty (hygiene; the counts above were
                // captured before this torrent existed).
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

    /// `alerts` (piece 2f): the event loop actually DELIVERS events, it is not
    /// merely wired. Adds the alpine magnet (the add itself needs no network)
    /// and requires the registered handler to receive at least one
    /// `EngineEvent.torrentAdded` whose id matches, within 10 s — and to have
    /// received it on the main thread.
    ///
    /// Two things keep this from passing vacuously:
    ///  1. It waits for a real event produced by the 200 ms alert-popping
    ///     loop, so a timer that never pops (or a mask that starves the alert)
    ///     cannot pass.
    ///  2. The handler records `Thread.isMainThread` at delivery time, so a
    ///     loop that delivered on the engine queue instead of @MainActor fails.
    ///
    /// Per the real-torrent caveat nothing here waits for or asserts
    /// torrent_finished / progress — the deterministic alert is the add-time
    /// one (`add_torrent_alert` is "always posted", alert_types.hpp @ f842b09).
    ///
    /// Unlike the other scenarios this one must NOT park the main thread:
    /// @MainActor delivery needs the main dispatch queue serviced, so the wait
    /// pumps the main run loop (see `waitForMainActorFlag`) instead of blocking
    /// on a semaphore.
    static func alertsScenario(_ scenario: String) -> Bool {
        let expectedMagnetID = "f6a86eee64d65f3f970f22f64e584dfbf3a76d84"
        let alpineMagnet = "magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84&dn=alpine-standard-3.24.1-x86_64.iso"

        let engine = LibTorrentEngine()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-alerts-\(UUID().uuidString)", isDirectory: true)

        // addedEvent/deliveredOnMain are written by the handler ON THE MAIN
        // ACTOR; scenarioFinished/outcome are written by the driving Task on
        // the cooperative pool and read on the main thread.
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
                        // Recorded HERE, inside the synchronous @MainActor
                        // handler: Thread.current is unavailable from
                        // asynchronous contexts, and this is the only place the
                        // delivering thread can be observed.
                        deliveredOnMain.value = Thread.isMainThread
                    }
                }

                let magnetID = try await engine.addMagnet(
                    link: alpineMagnet, options: TorrentAddOptions(savePath: tempDir))

                // Bounded poll using Task.sleep — this never blocks a thread,
                // so the main thread stays free to service @MainActor delivery.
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
                // The asserted value is isMainThread. A literal dispatch queue
                // label is NOT reachable from Swift on this SDK:
                // dispatch_get_main_queue() is DISPATCH_SWIFT_UNAVAILABLE, and
                // dispatch_get_current_queue() is API_DEPRECATED("unsupported
                // interface") whose own docs say comparing it to the main queue
                // "is not a valid way to test whether code is executing on the
                // main thread". Thread.isMainThread is the check the SDK points
                // at instead, and it is exactly what distinguishes @MainActor
                // delivery from delivery on the engine's serial queue.
                report(scenario, "main-thread", passed: onMain,
                       detail: "isMainThread=\(onMain)")
                ok = ok && onMain

                // stop() is async but not throwing.
                await engine.stop()
            } catch {
                report(scenario, "execution", passed: false, detail: "error: \(error)")
                ok = false
            }
            outcome.value = ok
        }

        // Main thread: pump the run loop so @MainActor delivery can happen,
        // until the driving Task finishes. The bound stays under the harness's
        // 20 s watchdog so this scenario reports its own failure instead of
        // racing the watchdog's SIGTERM.
        if !waitForMainActorFlag(scenarioFinished, timeout: 15) {
            report(scenario, "execution", passed: false,
                   detail: "scenario did not finish within 15s")
        }
        return outcome.value
    }

    /// `resume` (piece 2j): fastresume data round-trips through the alert
    /// loop, a re-add genuinely CONSUMES the blob, and session state
    /// persists across an engine restart. A fifth check (2026-12-27,
    /// ".part" naming Enhancement) pins the RESUME-CONSISTENCY half of the
    /// partial-file feature: the engine's ".part" renames are visible via
    /// files() and persist through the blob's "mapped_files" key.
    ///
    /// ## Four checks (+ the part-names-in-blob leg)
    ///  1. `blob-nonempty` — request resume data for the fixture (a
    ///     multi-file torrent: name `test1`, 4 files) and require the
    ///     delivered blob to be non-empty, to contain the fixture's
    ///     bencoded name (`4:name5:test1`), and to contain the
    ///     `file_priority` key. The priority key is SEEDED by deselecting
    ///     the torrent's first file beforehand: libtorrent emits
    ///     `file_priority` exactly when the torrent has non-default file
    ///     priorities (write_resume_data.cpp @ f842b09), so its presence is
    ///     a deterministic fact about what this scenario set — and it proves
    ///     the blob carries resume STATE, not just metadata. A non-empty
    ///     blob lacking it would pass a mere non-empty check. (The fixture
    ///     is MULTI-file — name `test1`, files a/bee/cee/dee — so the
    ///     baseline guard is "non-empty and all .normal", and the
    ///     discriminator compares the whole priority vector.)
    ///  2. `readd-with-blob` — remove the torrent, re-add from the original
    ///     `.torrent` Data WITH the blob. The fixture already carries
    ///     metadata, so "metadata present" alone could pass with the blob
    ///     ignored — the blob-consumption discriminator is the file
    ///     priority: with the blob the re-added torrent comes back with
    ///     file 0 deselected; without the blob everything reads default
    ///     priority. Also asserts id equality and piece count > 0 (spec:
    ///     metadata present, no network wait).
    ///  3. `session-state-written` — after stop(), the resume directory
    ///     holds the session-state file the implementation wrote (name from
    ///     `LibTorrentEngine.sessionStateFileName` — the single source of
    ///     truth, not a duplicated literal), size > 0, a bencoded dict
    ///     carrying the `settings` and `dht state` keys — so an unrelated
    ///     file cannot satisfy it — plus the per-torrent blob file the
    ///     engine auto-persisted when the request completed.
    ///  4. `reload` — a fresh engine on the same directory starts cleanly.
    ///     The asserted promise is exactly what the implementation promises:
    ///     session state (settings + DHT) is restored, but torrents are NOT
    ///     — libtorrent documents that torrents are not part of the
    ///     session_params state ("The torrents in a session are not part of
    ///     the session_params state, they have to be restored separately",
    ///     session_params.hpp @ f842b09). So `torrents().count == 0` after
    ///     reload, and the count is printed. Re-adding is the caller's job,
    ///     using the per-torrent blobs check (3) persisted — which check (2)
    ///     already proved works.
    ///
    /// The saveResumeData() completion arrives through the same 200 ms
    /// alert-popping loop as 2f's events, on the engine's serial queue —
    /// never on the caller's thread. No @MainActor delivery is asserted
    /// here, so the DispatchSemaphore bridge is used, as in the
    /// `session`/`addremove` scenarios above (the retired
    /// status/files/peers/limits scenarios used the same bridge).
    static func resumeScenario(_ scenario: String) -> Bool {
        let expectedName = "test1"
        // The bencode fragment the blob must carry for the fixture's name:
        // <len>:name<len>:test1. write_resume_data emits "name" whenever the
        // torrent has metadata (torrent::write_resume_data: `if
        // (valid_metadata()) ret.name = m_torrent_file->name()` @ f842b09),
        // so this is deterministic. "test1" is 5 bytes, so the fragment is
        // 4:name5:test1.
        let nameFragment = "4:name5:test1"
        // The resume-state marker: "file_priority" is emitted exactly when
        // the torrent has non-default file priorities — which this scenario
        // seeds by deselecting file 0 before the request.
        let priorityKeyFragment = "file_priority"
        // The embedded-metadata pin (bridge fix, quit/restart piece):
        // -saveResumeData passes torrent_handle::save_info_dict, so a blob
        // saved from a torrent that HAS metadata carries the info dict —
        // bencode `4:info` immediately followed by the dict's `d`, i.e. the
        // fragment "4:infod". This is what makes a magnet restore
        // self-contained: the re-add gets a piece count to anchor the saved
        // have_pieces to, instead of an info-hash with no metadata (which
        // restores as 0% progress). The fixture has metadata from add, so
        // the fragment is deterministic offline; without the flag it is
        // absent, which is the regression this pin catches.
        let infoDictFragment = "4:infod"

        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("test1.torrent")

        let engine = LibTorrentEngine()
        // Save path and resume directory are SEPARATE temp dirs: the resume
        // directory must contain only what the implementation wrote, so an
        // unrelated file cannot satisfy check (3).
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
            // The expected priority vector after deselecting file 0 — set in
            // check (1) from the live baseline, compared in check (2) as the
            // blob-consumption discriminator.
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
                    // Wait for the metadata-derived status fields. The add
                    // carries the .torrent, so this is immediate; the poll
                    // costs nothing and cannot mask a slow add.
                    var waited = 0.0
                    while waited < 5 {
                        let status = try await torrent.status()
                        if status.name == expectedName, status.totalSize > 0 { break }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        waited += 0.1
                    }

                    // ".part" naming (Enhancement, 2026-12-27): wait until
                    // the engine's naming pass has renamed the fixture's
                    // files. files() reports CURRENT names
                    // (TorrentFile.name — LibTorrentTorrent.mapFile maps
                    // LTFile.currentName), so the ".part" suffix is
                    // observable at the ENGINE level, not just on disk
                    // (nothing is on disk here — the fixture has no data).
                    // The add-time pass (and the add_torrent_alert drain
                    // behind it) makes this near-immediate; the bound keeps
                    // a broken trigger a failure.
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

                    // Seed the resume state: deselect the torrent's first
                    // file. The baseline read first proves the write below
                    // changed something (the files scenario's pattern); the
                    // fixture is multi-file, so the guard is "non-empty and
                    // all .normal" rather than a specific count.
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

                    // Request the blob. The completion arrives via the alert
                    // loop; the registry's bounded timeout fails the call
                    // rather than letting it hang if no alert ever answers.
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

                    // ".part" naming leg (Enhancement, 2026-12-27): the
                    // engine's ".part" pass has renamed the fixture's files
                    // by the time this blob was requested (the add's
                    // add_torrent_alert triggered it; the polls above span
                    // several alert-loop ticks), and the renames PERSIST
                    // through the resume data — write_resume_data.cpp:204-214
                    // exports them under the "mapped_files" key. So the blob
                    // must carry both the key and a ".part" name. This is the
                    // resume-consistency proof: on re-add libtorrent imports
                    // these (torrent.cpp:2050) and its hash-check resolves
                    // names THROUGH them (torrent.cpp:2171), so a ".part"
                    // file on disk still matches its resume data. (The
                    // physical-rename and rename-back halves are proven by
                    // `addremove`'s part-apply / part-complete legs; the
                    // re-add consumption side is proven by check (2)'s
                    // priority discriminator plus this fragment.)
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

                    // Metadata present without waiting for the network.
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

                    // Piece count > 0 (spec: metadata present).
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
                    // comes back deselected (the whole vector from check (1)
                    // must match). A re-add that ignored the blob (or one
                    // made without it) reads all-default priority here —
                    // the metadata checks above cannot tell the two apart,
                    // because the fixture carries its own metadata.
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
                            // Report what was actually seen, not just "no".
                            priorities = (try? await readded.filePriorities()) ?? []
                        }
                    }
                    let consumedOK = !deselectedPriorities.isEmpty
                        && priorities == deselectedPriorities

                    let passed = idOK && metadataOK && pieceOK && consumedOK
                    // Built outside the interpolation: Swift cannot nest one
                    // interpolation inside another (the 2g lesson).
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
                // stop() persists the session state (protocol promise) and the
                // per-torrent blob was auto-persisted when the request
                // completed. Names come from the engine's own constants.
                await engine.stop()
                let stateURL = resumeDir.appendingPathComponent(
                    LibTorrentEngine.sessionStateFileName)
                let blobFileName = LibTorrentEngine.resumeBlobFileName(id: torrentID)
                let blobURL = resumeDir.appendingPathComponent(blobFileName)
                let stateData = (try? Data(contentsOf: stateURL)) ?? Data()
                let blobFileData = (try? Data(contentsOf: blobURL)) ?? Data()
                let stateText = String(decoding: stateData, as: UTF8.self)
                // Content check: a bencoded dictionary ("d") carrying the
                // settings pack and the DHT state — proves this is the file
                // the implementation wrote, not an unrelated file that
                // happens to sit in the directory.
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
                // Asserts exactly what the implementation promises (doc
                // comment): session state restored, torrents NOT auto-added.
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

    // MARK: - ".part" naming leg helpers (Enhancement, 2026-12-27)

    /// Whether a path exists on disk (the ".part" leg's observation point —
    /// the physical rename is the proof, so the leg looks at the filesystem,
    /// not at engine queries).
    static func diskFileExists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// The bytes of a minimal single-file v1 `.torrent` for the ".part"
    /// selftest leg: one file "partproof.bin", 32768 bytes of 0x00, ONE piece
    /// of 32768, no announce key (no tracker traffic — the test1 fixture's
    /// pattern, so the leg is deterministic and offline).
    ///
    /// The piece hash is the SHA-1 of 32768 zero bytes, precomputed on this
    /// host with `dd if=/dev/zero bs=32768 count=1 | shasum -a 1` =
    /// 5188431849b4613152fd7bdba6a3ff0a4fd6424b (the bytes below, in order).
    /// Bencode dict keys must be sorted: "length" < "name" < "piece length" <
    /// "pieces" (the space 0x20 in "piece length" sorts before 's' 0x73, so
    /// "piece length" precedes "pieces"). Structure: d 4:info d <info> e e.
    static func partproofTorrentData() -> Data {
        let sha1OfZeros: [UInt8] = [
            0x51, 0x88, 0x43, 0x18, 0x49, 0xb4, 0x61, 0x31, 0x52, 0xfd,
            0x7b, 0xdb, 0xa6, 0xa3, 0xff, 0x0a, 0x4f, 0xd6, 0x42, 0x4b,
        ]
        var out = Data((
            "d4:infod6:lengthi32768e4:name13:partproof.bin"
                + "12:piece lengthi32768e6:pieces20:").utf8)
        out.append(contentsOf: sha1OfZeros)
        out.append(Data("ee".utf8))
        return out
    }
}
