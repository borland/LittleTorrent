import Foundation

// Headless selftest harness (piece 2c).
//
// When the environment variable LT_SELFTEST=<scenario> is set, LittleTorrentApp's
// init calls SelfTest.run(scenario:) instead of entering the GUI. Each scenario
// prints "SELFTEST[<scenario>]: PASS <check>" / "FAIL <check>" lines to stdout
// and the process exits 0 only if every check in the scenario passed.
//
// scripts/run-selftest.sh drives this and additionally requires a positive
// "SELFTEST[<scenario>]: PASS" line in the output, so a scenario that silently
// no-ops cannot pass. Later pieces add scenarios to `registry` below without
// touching the launch code.
//
// PASS lines print the asserted values, not just "ok" — a semantically wrong
// value should be visible in the output (see step 2 executor risks in
// breakdown-2.md).

enum SelfTest {

    // MARK: - Entry point

    /// Runs the named scenario and terminates the process: exit(0) if every
    /// check passed, exit(1) otherwise (including unknown scenarios). Never
    /// returns.
    static func run(scenario: String) -> Never {
        guard let checks = registry[scenario] else {
            report(scenario, "unknown-scenario", passed: false, detail: "available: \(registry.keys.sorted())")
            finish(passed: false)
        }
        let passed = checks(scenario)
        finish(passed: passed)
    }

    // MARK: - Scenario registry

    /// Each scenario reports its individual checks (via `report`) and returns
    /// true only if all of them passed.
    private static let registry: [String: (String) -> Bool] = [
        "session": sessionScenario,
        "addremove": addremoveScenario,
        "status": statusScenario,
        "alerts": alertsScenario,
    ]

    // MARK: - Scenarios

    /// `session` (piece 2c, extended by 2d): the bridge chain works end to
    /// end — libtorrent's version is reachable through Swift -> Obj-C++ ->
    /// libtorrent and equals the pinned four-component string 2.1.3.0; the
    /// engine reports honest capabilities (exactly {dht, peerEncryptionMSEPE},
    /// and explicitly NOT httpsTrackers on the built-in-crypto build); and the
    /// engine lifecycle (start with a temp save path, then stop) runs cleanly
    /// through the real LTSession bridge.
    private static func sessionScenario(_ scenario: String) -> Bool {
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
    private static func addremoveScenario(_ scenario: String) -> Bool {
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
    private static func statusScenario(_ scenario: String) -> Bool {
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
    private static func alertsScenario(_ scenario: String) -> Bool {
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

    /// Waits until `flag.value` is true or `timeout` seconds elapse, WITHOUT
    /// parking the main thread: the main run loop is pumped instead, so the
    /// main dispatch queue — and therefore `@MainActor` work such as engine
    /// event delivery — keeps running.
    ///
    /// This is why piece 2f's `alerts` scenario cannot reuse the
    /// `DispatchSemaphore.wait()` pattern the other scenarios use: a semaphore
    /// parks the main thread, which makes main-actor delivery impossible, so
    /// the scenario could never observe an event and would fail for the wrong
    /// reason.
    private static func waitForMainActorFlag(_ flag: SyncFlag, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !flag.value {
            if Date() >= deadline {
                return false
            }
            // Pump in short slices; the trailing sleep bounds the spin in case
            // the run loop has no sources in this mode and returns at once.
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            Thread.sleep(forTimeInterval: 0.002)
        }
        return true
    }

    /// Reference-type flag: lets a scenario's closures record an outcome
    /// without capturing a mutable local (which strict concurrency forbids).
    ///
    /// Lock-guarded so the value can be polled safely across threads. The
    /// `session`/`addremove`/`status` scenarios read it after a semaphore's
    /// happens-before edge; piece 2f's `alerts` scenario polls it from the main
    /// thread while the driving Task writes it from the cooperative pool, where
    /// there is no such edge.
    private final class SyncFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = false

        var value: Bool {
            get {
                lock.lock()
                defer { lock.unlock() }
                return stored
            }
            set {
                lock.lock()
                stored = newValue
                lock.unlock()
            }
        }
    }

    /// Human-readable rendering of capability flags for PASS-line details —
    /// the asserted values, not just "ok" (step 2 pass/fail discipline).
    private static func capabilityDetail(_ caps: EngineCapabilities) -> String {
        "dht=\(caps.contains(.dht)) "
            + "peerEncryptionMSEPE=\(caps.contains(.peerEncryptionMSEPE)) "
            + "httpsTrackers=\(caps.contains(.httpsTrackers))"
    }

    // MARK: - Reporting

    /// Prints one "SELFTEST[<scenario>]: PASS|FAIL <check> <detail>" line and
    /// flushes stdout (the process exits immediately afterwards; explicit flush
    /// removes any doubt about buffered output when stdout is a pipe).
    private static func report(_ scenario: String, _ check: String, passed: Bool, detail: String) {
        let suffix = detail.isEmpty ? "" : " \(detail)"
        print("SELFTEST[\(scenario)]: \(passed ? "PASS" : "FAIL") \(check)\(suffix)")
        fflush(stdout)
    }

    private static func finish(passed: Bool) -> Never {
        fflush(stdout)
        exit(passed ? 0 : 1)
    }
}