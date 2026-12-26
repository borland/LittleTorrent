import Foundation

// sessionScenario, addremoveScenario, statusScenario, alertsScenario, limitsScenario, resumeScenario — new scenarios of this
// functionality go here, and get registered in SelfTest.swift's registry.

extension SelfTest {
    /// `session` (piece 2c, extended by 2d): the bridge chain works end to
    /// end — libtorrent's version is reachable through Swift -> Obj-C++ ->
    /// libtorrent and equals the pinned four-component string 2.1.3.0; the
    /// engine reports honest capabilities (exactly {dht, peerEncryptionMSEPE},
    /// and explicitly NOT httpsTrackers on the built-in-crypto build); and the
    /// engine lifecycle (start with a temp save path, then stop) runs cleanly
    /// through the real LTSession bridge.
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

        return versionOK && capsOK && lifecycleOK.value
    }

    /// `addremove` (piece 2e): adding and removing torrents works end to
    /// end through the real bridge — magnet add (no network needed for the
    /// add itself; the alpine fixture from plan.md step 5) returns the
    /// expected info-hash and is visible via the engine's torrent access;
    /// file add (test/fixtures/test1.torrent, libtorrent's own test fixture
    /// — no announce URL, so no tracker traffic) yields a torrent with a
    /// non-empty name via the status snapshot; both removes leave the
    /// session empty. Per the real-torrent caveat (decisions.md / plan.md
    /// step 5), NOTHING here asserts peers, trackers, or download progress.
    ///
    /// The fixture directory is passed by scripts/run-selftest.sh via
    /// LT_FIXTURE_DIR (the app bundle deliberately does not contain test
    /// fixtures).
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

                // (2) File add from Data: a torrent must exist with a
                // non-empty name (via the status snapshot).
                let torrentData = try Data(contentsOf: fixtureURL)
                let fileID = try await engine.addTorrent(data: torrentData, options: options)
                let fileVisible = await engine.torrent(id: fileID) != nil
                let fileName = (try? await engine.torrent(id: fileID)?.status())?.name ?? ""
                let countAfterFileAdd = await engine.torrents().count
                let fileOK = fileVisible && !fileName.isEmpty && countAfterFileAdd == 1
                report(scenario, "file-add", passed: fileOK,
                       detail: "id=\(fileID) name=\(fileName.isEmpty ? "<empty>" : fileName) "
                             + "visible=\(fileVisible) count=\(countAfterFileAdd)")
                ok = ok && fileOK

                // Remove the file torrent; count must drop to 0.
                try await engine.removeTorrent(id: fileID, deleteFiles: false)
                let countAfterFileRemove = await engine.torrents().count

                // (3) Both removals verified.
                let removeOK = countAfterMagnetRemove == 0 && countAfterFileRemove == 0
                report(scenario, "remove", passed: removeOK,
                       detail: "magnet-remove count=\(countAfterMagnetRemove) "
                             + "file-remove count=\(countAfterFileRemove)")
                ok = ok && removeOK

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

    /// `status` (piece 2f): the status-snapshot path reports real facts about
    /// an added torrent. Adds test/fixtures/test1.torrent (libtorrent's own
    /// fixture — verified to carry no `announce` key, so no tracker traffic)
    /// and asserts, within a bounded poll, that the snapshot carries the
    /// fixture's name, a positive total size, progress exactly 0.0, and a valid
    /// state.
    ///
    /// The `wantedSize > 0` precondition is what makes the progress assertion
    /// non-vacuous: `mapStatus` falls back to progress 0.0 when the wanted size
    /// is unknown, so without it `progress == 0.0` could pass without measuring
    /// anything at all.
    ///
    /// Per the real-torrent caveat (decisions.md / plan.md step 7) nothing here
    /// asserts peers, trackers, or progress over time.
    static func statusScenario(_ scenario: String) -> Bool {
        let expectedName = "test1"

        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("test1.torrent")

        let engine = LibTorrentEngine()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-status-\(UUID().uuidString)", isDirectory: true)

        // Same semaphore bridge as `session`/`addremove`: the Task runs on the
        // cooperative pool, not the blocked main thread. This scenario asserts
        // no @MainActor delivery, so parking the main thread is safe here.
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
                let torrentData = try Data(contentsOf: fixtureURL)
                let id = try await engine.addTorrent(data: torrentData, options: options)

                // Bounded poll: immediately after the add the snapshot may not
                // yet carry metadata-derived sizes.
                var snapshot: TorrentStatus?
                var pollError = "none"
                var waited = 0.0
                while waited < 5 {
                    if let torrent = await engine.torrent(id: id) {
                        do {
                            let candidate = try await torrent.status()
                            if !candidate.name.isEmpty, candidate.totalSize > 0,
                               candidate.wantedSize > 0 {
                                snapshot = candidate
                                break
                            }
                        } catch {
                            pollError = "\(error)"
                        }
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }

                guard let status = snapshot else {
                    report(scenario, "snapshot", passed: false,
                           detail: "no snapshot with name + totalSize>0 + wantedSize>0 "
                                 + "within 5s (lastError: \(pollError))")
                    ok = false
                    await engine.stop()
                    outcome.value = ok
                    return
                }

                let nameOK = status.name == expectedName
                report(scenario, "name", passed: nameOK,
                       detail: "name=\(status.name) expected=\(expectedName) id=\(id)")
                ok = ok && nameOK

                let sizeOK = status.totalSize > 0
                report(scenario, "size", passed: sizeOK,
                       detail: "total=\(status.totalSize) wanted=\(status.wantedSize) "
                             + "hasMetadata=\(status.hasMetadata)")
                ok = ok && sizeOK

                let progressOK = status.progress == 0.0
                report(scenario, "progress", passed: progressOK,
                       detail: "progress=\(status.progress) total=\(status.totalSize) "
                             + "wanted=\(status.wantedSize) waitedS="
                             + String(format: "%.1f", waited))
                ok = ok && progressOK

                // A torrent added WITHOUT TorrentAddOptions.paused must never
                // come back as .paused (the user-paused case).
                //
                // Why this does NOT assert isActive: libtorrent initialises
                // add_torrent_params::flags with torrent_flags::default_flags,
                // which INCLUDES `auto_managed | paused` (add_torrent_params.hpp:223
                // and torrent_flags.hpp:361-365 @ f842b09). A freshly added
                // torrent is therefore paused at the flag level until
                // libtorrent's queuing mechanism picks it up — precisely the
                // window this scenario reads in — and 2e's recorded mapping
                // correctly reports that as .queued. Requiring an active state
                // here would be a timing-dependent guess, not a fact.
                //
                // `state != .paused` holds deterministically across that window
                // and is still non-vacuous: it proves the auto-managed flag
                // survived the bridge, since paused + !autoManaged would map to
                // .paused and fail.
                let stateOK = status.state != .paused
                report(scenario, "state", passed: stateOK,
                       detail: "state=\(status.state) isActive=\(status.state.isActive) "
                             + "autoManaged=\(status.autoManaged) "
                             + "queuePosition=\(status.queuePosition)")
                ok = ok && stateOK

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
    ///  1. It waits for a real event produced by the ~100 ms alert-popping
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

    /// `limits` (piece 2i): global and per-torrent speed limits round-trip,
    /// pause/resume move the torrent out of and back into the paused state,
    /// and the queue-position and auto-manage controls actually take effect.
    ///
    /// ## Every mutator here is asynchronous — every read-back polls
    ///
    /// Verified in the vendored libtorrent source @ f842b09 rather than assumed:
    ///  - `torrent_handle::set_upload_limit` / `set_download_limit` are
    ///    `async_call`s (src/torrent_handle.cpp:600-615) while
    ///    `upload_limit()` / `download_limit()` are `sync_call_ret`s (:606-620).
    ///  - `torrent_handle::pause` / `resume` are `async_call`s (:661-664,
    ///    :781-784) while `flags()` is a `sync_call_ret` (:666-669).
    ///  - all five `queue_position_*()` calls are `async_call`s (:792-817)
    ///    while `queue_position()` is a `sync_call_ret` (:786-790).
    ///  - `session_handle::apply_settings` — the route to
    ///    `settings_pack::download_rate_limit` / `upload_rate_limit` — is an
    ///    `async_call` (src/session_handle.cpp:993) while `get_settings()` is
    ///    a `sync_call_ret` (:996). The stale value here lives in the APPLIED
    ///    settings, and libtorrent posts no alert for a settings change, so a
    ///    bounded poll is the only way to observe the write.
    ///
    /// A set-then-read would return the PREVIOUS value and pass or fail on a
    /// race, exactly as piece 2g's `prioritize_files()` did.
    ///
    /// ## Why "pause -> state is paused" needs auto-manage turned off
    ///
    /// The 2i spec asks for "pause -> status state is paused (deterministic)".
    /// **`torrent::pause()` does not clear `torrent_flags::auto_managed`.** It
    /// calls `set_paused(true, flags)` (src/torrent.cpp:10599 -> :10808), which
    /// writes only `m_paused`; the sole writer of `m_auto_managed` is
    /// `torrent::auto_managed(bool)` (:10355), reachable at ABI 2 only through
    /// `set_flags`/`unset_flags` because `torrent_handle::auto_managed(bool)`
    /// is inside `#if TORRENT_ABI_VERSION == 1`.
    ///
    /// A freshly added torrent is auto-managed (`torrent_flags::default_flags`,
    /// recorded by piece 2f), and the engine's state mapping is
    /// `queued = paused && autoManaged`. So `pause()` on an untouched torrent
    /// reports `.queued`, not `.paused` — the spec's literal assertion cannot
    /// hold for an auto-managed torrent.
    ///
    /// This check therefore pauses a torrent whose auto-manage flag has been
    /// cleared, which is what makes the pause *user-owned* and the state
    /// deterministic. That is not a workaround for a bug: libtorrent's own
    /// auto-manager deliberately UN-pauses auto-managed torrents within its
    /// limits (`session_impl::auto_manage_torrents` -> `set_paused(false)`,
    /// src/session_impl.cpp:4590-4600), so asserting a stable paused state on
    /// an auto-managed torrent would encode a timing guess — the same trap
    /// piece 2f's `isActive`, 2g's `wantedSize` and 2h's tracker `state`
    /// assertions hit.
    ///
    /// The auto-managed case is still checked, but on the fact that CANNOT
    /// flake: that `pause()` leaves `autoManaged` set. The resulting state is
    /// printed as evidence and not asserted, for the reason above.
    ///
    /// ## Why two torrents
    ///
    /// With one torrent in the download queue, moving it down or to the back is
    /// clamped to the slot it already occupies (`session_impl::set_queue_position`
    /// clamps `p` to `prev(end_index())`, src/session_impl.cpp:5188), so the
    /// read-back could not distinguish "the move worked" from "the move was a
    /// no-op". Two torrents give the moves somewhere to go, and make the
    /// swap of the two positions itself an assertion.
    ///
    /// Positions are deterministic: a torrent's `m_sequence_number` starts at
    /// `no_pos` (src/torrent.cpp:260) and its constructor's
    /// `set_queue_position(last_pos)` (:2599) takes the insert branch
    /// (`session_impl.cpp:5143-5151`), giving it `end_index()` — so torrents
    /// hold the slots in add order. Nothing else reorders the queue:
    /// `recalculate_auto_managed_torrents` partial_sorts COPIES of the lists
    /// (:4566-4582) and `pause`/`resume` never call `set_queue_position`.
    ///
    /// Network independence: both fixtures carry no `announce` key
    /// (pieces 2e/2g/2h), so nothing here touches the network.
    ///
    /// Threading: no @MainActor delivery is asserted, so the DispatchSemaphore
    /// bridge is used, as in session/addremove/status/files/peers.
    static func limitsScenario(_ scenario: String) -> Bool {
        // The spec's value for the round-trip, used at both levels.
        let limit = 1_234_567

        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let singleURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("test1.torrent")
        let multiURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("multifile.torrent")

        let engine = LibTorrentEngine()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-limits-\(UUID().uuidString)", isDirectory: true)

        let outcome = SyncFlag()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            defer { semaphore.signal() }
            var ok = true
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let settings = SessionSettings(savePath: tempDir, resumeDirectory: tempDir)
                try await engine.start(settings: settings)

                // Add order fixes the download-queue slots (see the doc comment).
                let firstID = try await engine.addTorrent(
                    data: try Data(contentsOf: singleURL),
                    options: TorrentAddOptions(savePath: tempDir))
                guard let first = await engine.torrent(id: firstID) else {
                    report(scenario, "execution", passed: false, detail: "first torrent not visible")
                    ok = false
                    await engine.stop()
                    outcome.value = ok
                    return
                }
                let secondID = try await engine.addTorrent(
                    data: try Data(contentsOf: multiURL),
                    options: TorrentAddOptions(savePath: tempDir))
                guard let second = await engine.torrent(id: secondID) else {
                    report(scenario, "execution", passed: false, detail: "second torrent not visible")
                    ok = false
                    await engine.stop()
                    outcome.value = ok
                    return
                }

                // ---- (1) global-limit-roundtrip -----------------------------------
                do {
                    let baselineDown = await engine.globalDownloadLimit()
                    let baselineUp = await engine.globalUploadLimit()
                    // libtorrent's documented unlimited value is 0, so a fresh
                    // session must read as nil at both ends.
                    let baselineOK = baselineDown == nil && baselineUp == nil

                    // The protocol's setGlobal*Limit members are NOT throwing.
                    await engine.setGlobalDownloadLimit(bytesPerSecond: limit)
                    await engine.setGlobalUploadLimit(bytesPerSecond: limit)
                    let set = await pollGlobalLimit(engine, expect: limit)
                    let setOK = set.down == limit && set.up == limit

                    // Removing the limit must come back off, which fails an
                    // implementation that only ever installs a limit.
                    await engine.setGlobalDownloadLimit(bytesPerSecond: nil)
                    await engine.setGlobalUploadLimit(bytesPerSecond: nil)
                    let cleared = await pollGlobalLimit(engine, expect: nil)
                    let clearOK = cleared.down == nil && cleared.up == nil

                    let passed = baselineOK && setOK && clearOK
                    report(scenario, "global-limit-roundtrip", passed: passed,
                           detail: "baseline=down:\(text(baselineDown))/up:\(text(baselineUp)) "
                                 + "set=down:\(text(set.down))/up:\(text(set.up)) "
                                 + "want=down:\(limit)/up:\(limit) "
                                 + "cleared=down:\(text(cleared.down))/up:\(text(cleared.up)) "
                                 + "wantCleared=nil/nil waitedS=\(joinedWait(seconds(set.waited), seconds(cleared.waited)))")
                    ok = ok && passed
                }

                // ---- (2) per-torrent-limit-roundtrip ------------------------------
                do {
                    let baselineDown = try await first.downloadLimit()
                    let baselineUp = try await first.uploadLimit()
                    // A torrent that has never had a limit set has no rate-limit
                    // class at all, so libtorrent reports -1 -> nil.
                    let baselineOK = baselineDown == nil && baselineUp == nil

                    try await first.setDownloadLimit(bytesPerSecond: limit)
                    try await first.setUploadLimit(bytesPerSecond: limit)
                    let set = await pollTorrentLimit(first, expect: limit)
                    let setOK = set.down == limit && set.up == limit

                    try await first.setDownloadLimit(bytesPerSecond: nil)
                    try await first.setUploadLimit(bytesPerSecond: nil)
                    let cleared = await pollTorrentLimit(first, expect: nil)
                    let clearOK = cleared.down == nil && cleared.up == nil

                    let passed = baselineOK && setOK && clearOK
                    report(scenario, "per-torrent-limit-roundtrip", passed: passed,
                           detail: "id=\(firstID) baseline=down:\(text(baselineDown))/up:\(text(baselineUp)) "
                                 + "set=down:\(text(set.down))/up:\(text(set.up)) "
                                 + "want=down:\(limit)/up:\(limit) "
                                 + "cleared=down:\(text(cleared.down))/up:\(text(cleared.up)) "
                                 + "wantCleared=nil/nil waitedS=\(joinedWait(seconds(set.waited), seconds(cleared.waited)))")
                    ok = ok && passed
                }

                // ---- (3) queue ----------------------------------------------------
                do {
                    var passed = true
                    var detail = ""

                    // Both torrents must hold distinct slots, in add order.
                    let start = await pollStatusPair(first, second,
                                                     firstExpected: 0, secondExpected: 1)
                    passed = passed && start.passed
                    detail += start.detail + " "

                    // Each move is verified on BOTH torrents, so a mutation that
                    // only moved one of them fails too.
                    let down = await applyAndVerify(first, second, "down",
                                                    firstExpected: 1, secondExpected: 0) {
                        try await first.moveQueuePosition(.down)
                    }
                    let top = await applyAndVerify(first, second, "top",
                                                   firstExpected: 0, secondExpected: 1) {
                        try await first.moveQueuePosition(.top)
                    }
                    let bottom = await applyAndVerify(first, second, "bottom",
                                                      firstExpected: 1, secondExpected: 0) {
                        try await first.moveQueuePosition(.bottom)
                    }
                    let up = await applyAndVerify(first, second, "up",
                                                  firstExpected: 0, secondExpected: 1) {
                        try await first.moveQueuePosition(.up)
                    }
                    let setTo1 = await applyAndVerify(first, second, "set1",
                                                      firstExpected: 1, secondExpected: 0) {
                        try await first.setQueuePosition(1)
                    }
                    let setTo0 = await applyAndVerify(first, second, "set0",
                                                      firstExpected: 0, secondExpected: 1) {
                        try await first.setQueuePosition(0)
                    }
                    // A negative position is invalid; the protocol says it throws.
                    var negativeThrew = false
                    do {
                        try await first.setQueuePosition(-1)
                    } catch is LibTorrentEngineError {
                        negativeThrew = true
                    }

                    // Auto-manage toggle round-trip: each write must be observed
                    // in the flag it names, in both directions.
                    try await second.setAutoManage(false)
                    let offSettled = await pollStatus(second, until: { !$0.autoManaged })
                    try await second.setAutoManage(true)
                    let onSettled = await pollStatus(second, until: { $0.autoManaged })
                    let autoOff = offSettled.status?.autoManaged
                    let autoOn = onSettled.status?.autoManaged
                    let autoToggleOK = autoOff == false && autoOn == true

                    passed = passed && down.passed && top.passed && bottom.passed
                        && up.passed && setTo1.passed && setTo0.passed
                        && negativeThrew && autoToggleOK

                    let autoText = "autoOff=\(autoOff.map(String.init) ?? "nil") "
                        + "autoOn=\(autoOn.map(String.init) ?? "nil")"
                    report(scenario, "queue", passed: passed,
                           detail: "first=\(firstID) second=\(secondID) "
                                 + "negativePositionThrew=\(negativeThrew) \(autoText) "
                                 + detail + down.detail + " " + top.detail + " "
                                 + bottom.detail + " " + up.detail + " "
                                 + setTo1.detail + " " + setTo0.detail)
                    ok = ok && passed
                }

                // ---- (4) pause-resume ---------------------------------------------
                // Done on `second`, whose auto-manage flag is cleared below: that
                // is what makes the paused state deterministic (see the doc
                // comment for why an auto-managed torrent cannot be asserted).
                do {
                    try await second.setAutoManage(false)
                    let settled = await pollStatus(second, until: { !$0.autoManaged })
                    let autoCleared = settled.status?.autoManaged
                    let unmanagedOK = autoCleared == false

                    // RESUME FIRST, so the pause that follows is a real
                    // transition instead of a no-op on a torrent that already
                    // happens to be paused. A freshly added torrent is paused by
                    // torrent_flags::default_flags (piece 2f) and the queue
                    // checks above may have left it either way — without this
                    // step "pause -> .paused" could pass without pause() doing
                    // anything at all. With auto-manage cleared the resume is
                    // deterministic: libtorrent's queue manager only acts on
                    // torrents in its auto-managed lists.
                    try await second.resume()
                    let started = await pollStatus(second, until: { $0.state.isActive })
                    let startOK = started.status?.state.isActive == true
                    let startName = started.status.map { stateName($0.state) } ?? "nil"

                    try await second.pause()
                    let paused = await pollStatus(second, until: { $0.state == .paused })
                    let pauseOK = paused.status?.state == .paused
                    let pausedName = paused.status.map { stateName($0.state) } ?? "nil"

                    try await second.resume()
                    let resumed = await pollStatus(second, until: { $0.state.isActive })
                    // "Leaves paused" means the state is active and is neither
                    // of the two paused-shaped states — which the engine's own
                    // mapping produces only while the paused flag is still set.
                    let resumeOK = resumed.status.map {
                        $0.state.isActive && $0.state != .paused && $0.state != .queued
                    } ?? false
                    let resumedName = resumed.status.map { stateName($0.state) } ?? "nil"

                    // The auto-managed case, asserted on the one fact that
                    // cannot flake: pause() leaves auto_managed set. The state
                    // it produces is printed as evidence and NOT asserted,
                    // because libtorrent's auto-manager is entitled to
                    // un-pause an auto-managed torrent at any point after this.
                    try await first.setAutoManage(true)
                    try await first.pause()
                    let autoPaused = await pollStatus(first, until: { $0.autoManaged })
                    let autoManagedAfterPause = autoPaused.status?.autoManaged
                    let autoManagedAfterPauseOK = autoManagedAfterPause == true
                    let autoStateName = autoPaused.status.map { stateName($0.state) } ?? "nil"
                    try await first.resume()

                    let stateText = startName + "->" + pausedName + "->" + resumedName
                    let autoText = "autoManagedAfterPause="
                        + (autoManagedAfterPause.map(String.init) ?? "nil")
                    let waitedText = seconds(started.waited) + "+" + seconds(paused.waited)
                        + "+" + seconds(resumed.waited)
                    let passed = unmanagedOK && startOK && pauseOK && resumeOK
                        && autoManagedAfterPauseOK
                    report(scenario, "pause-resume", passed: passed,
                           detail: "id=\(secondID) autoCleared=\(unmanagedOK) "
                                 + "state \(stateText) activeBeforePause=\(startOK) "
                                 + "activeAfterResume=\(resumeOK) | auto-managed torrent "
                                 + "id=\(firstID): \(autoText) "
                                 + "stateAfterPause=\(autoStateName) "
                                 + "(stateAfterPause printed, not asserted — libtorrent's "
                                 + "auto-manager may un-pause an auto-managed torrent) "
                                 + "waitedS=\(waitedText)")
                    ok = ok && passed
                }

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

    /// `resume` (piece 2j): fastresume data round-trips through the alert
    /// loop, a re-add genuinely CONSUMES the blob, and session state
    /// persists across an engine restart.
    ///
    /// ## Four checks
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
    /// The saveResumeData() completion arrives through the same ~100 ms
    /// alert-popping loop as 2f's events, on the engine's serial queue —
    /// never on the caller's thread. No @MainActor delivery is asserted
    /// here, so the DispatchSemaphore bridge is used, as in
    /// session/addremove/status/files/peers/limits.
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
}
