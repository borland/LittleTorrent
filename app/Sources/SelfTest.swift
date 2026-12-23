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
        "files": filesScenario,
        "peers": peersScenario,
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

    /// `files` (piece 2g): the file list, the priority round-trip and the
    /// piece-status snapshot report real facts about a genuinely MULTI-FILE
    /// torrent.
    ///
    /// Fixture: `test/fixtures/multifile.torrent` — libtorrent's own
    /// `test/test_torrents/v2_identical_files.torrent`, copied unmodified. It was
    /// verified multi-file BEFORE any assertion was built on it: its info dict
    /// carries `files` as a LIST of 3 entries (`a`, `b`, `c`, 65536 bytes each,
    /// 196608 total), 12 pieces of 16384 bytes, and no `announce` / `url-list`
    /// key at all — so nothing here can touch the network (decisions.md
    /// real-torrent caveat). Its validity is not this scenario's assumption
    /// either: libtorrent's own `test/test_torrent_info.cpp` loads the same file.
    ///
    /// Three checks:
    ///  1. `file-count` — the exact file count, every file's index, name and
    ///     size, and every file's progress being 0.0 (nothing is on disk).
    ///  2. `priorities-roundtrip` — deselect one file, read the priorities back,
    ///     re-select it and read them back again.
    ///  3. `piece-status` — the exact piece count and piece length, a bitmap as
    ///     long as the piece count, and every piece absent.
    ///
    /// NON-VACUITY, by construction:
    ///  - Every asserted value is the fixture's real content (decoded from its
    ///    bencode), not "count >= 2" on an unverified fixture.
    ///  - The round-trip reads the BASELINE before writing anything, so the
    ///    "don't download" subset is provably different from the default; it then
    ///    requires the files it NEVER wrote to still read back as they did, so a
    ///    write that clobbered the whole torrent fails too. libtorrent's priority
    ///    write is asynchronous, so both reads are bounded polls: a write that
    ///    never lands fails instead of passing.
    ///  - `piecesPresent == 0` against an exact pieceCount fails for any
    ///    implementation that reported every piece present or an empty bitmap.
    ///
    /// DELIBERATE omission: this does NOT assert that deselecting a file shrinks
    /// `TorrentStatus.wantedSize`. libtorrent's `total_wanted` is
    /// `min(size_on_disk, calc_bytes(files, picker.want()))` and falls back to
    /// the FULL size when the torrent has no piece picker yet
    /// (torrent.cpp:4693 `if (!has_picker()) return;`), which a freshly added,
    /// not-yet-started torrent may not have — asserting it would encode a timing
    /// guess rather than a fact, the same trap 2f's `isActive` assertion hit.
    /// The value is printed in the details as evidence, not asserted.
    ///
    /// Threading: no @MainActor delivery is asserted here, so this scenario uses
    /// the same DispatchSemaphore bridge as session/addremove/status.
    private static func filesScenario(_ scenario: String) -> Bool {
        // The fixture's real contents — decoded from its bencode, not assumed.
        //
        // The expected file paths carry the torrent-name prefix ("identical/a",
        // not "a"): this is a v2 torrent, and libtorrent roots a v2 file tree at
        // the torrent's own name — torrent_info.cpp:1258-1264 passes `name` as
        // extract_files2's root_dir, so every v2 path gains the prefix, while a
        // v1 torrent's paths do not. The bridge reports libtorrent's file list
        // verbatim (file_storage::file_path, the torrent-relative path) rather
        // than stripping a prefix it would have to guess at.
        let expectedName = "identical"
        let expectedFileNames = ["identical/a", "identical/b", "identical/c"]
        let expectedFileSize: Int64 = 65_536
        let expectedPieceCount = 12
        let expectedPieceLength = 16_384
        // The file deselected for the round-trip, and the index it sits at.
        let deselectedIndex = 1

        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("multifile.torrent")

        let engine = LibTorrentEngine()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-files-\(UUID().uuidString)", isDirectory: true)

        let outcome = SyncFlag()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            defer { semaphore.signal() }
            var ok = true
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let settings = SessionSettings(savePath: tempDir, resumeDirectory: tempDir)
                try await engine.start(settings: settings)
                let torrentData = try Data(contentsOf: fixtureURL)
                let id = try await engine.addTorrent(
                    data: torrentData, options: TorrentAddOptions(savePath: tempDir))
                guard let torrent = await engine.torrent(id: id) else {
                    report(scenario, "execution", passed: false, detail: "torrent not visible")
                    ok = false
                    await engine.stop()
                    outcome.value = ok
                    return
                }

                // ---- (1) file-count ------------------------------------------------
                // Bounded poll: the file list needs metadata. The add carries the
                // .torrent, so it is available immediately, but polling costs
                // nothing and cannot mask a slow add.
                var files: [TorrentFile] = []
                var waited = 0.0
                while waited < 4 {
                    if let listed = try? await torrent.files(), !listed.isEmpty {
                        files = listed
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }

                let before = try await torrent.status()
                let countOK = files.count == expectedFileNames.count
                let nameOK = before.name == expectedName
                let indicesOK = files.map(\.index) == Array(0..<files.count)
                let namesOK = files.map(\.name) == expectedFileNames
                let sizesOK = files.allSatisfy { $0.size == expectedFileSize }
                // Nothing is on disk in a fresh temp save path, so every file's
                // progress must be exactly 0.0. This also proves the size path is
                // live: mapFile falls back to 1.0 only for a zero-byte file.
                let progressOK = files.allSatisfy { $0.progress == 0.0 }
                let fileOK = countOK && nameOK && indicesOK && namesOK && sizesOK && progressOK
                // Built OUTSIDE the interpolation below: Swift's string
                // interpolation parser cannot nest one interpolation inside
                // another (the inner `)` closes the outer `\(`).
                let fileDescriptions = files
                    .map { "\($0.index):\($0.name):\($0.size)B:\($0.progress)" }
                    .joined(separator: " ")
                report(scenario, "file-count", passed: fileOK,
                       detail: "id=\(id) name=\(before.name) expected=\(expectedName) "
                             + "count=\(files.count) expected=\(expectedFileNames.count) "
                             + "files=[\(fileDescriptions)] "
                             + "total=\(before.totalSize) wanted=\(before.wantedSize) "
                             + "waitedS=\(String(format: "%.1f", waited))")
                ok = ok && fileOK

                // ---- (2) priorities-roundtrip --------------------------------------
                // Read the BASELINE before writing: libtorrent reports its
                // default_priority for every file of a torrent with no explicit
                // priorities, so nothing may be .notDownloaded yet. Without this
                // read the round-trip could not tell "wrote dont_download" from
                // "read back a value that was already there".
                let baseline = try await torrent.filePriorities()
                guard baseline.count == files.count else {
                    report(scenario, "priorities-roundtrip", passed: false,
                           detail: "baseline unavailable: \(baseline.count) priorities for "
                                 + "\(files.count) files: \(baseline)")
                    ok = false
                    await engine.stop()
                    outcome.value = ok
                    return
                }
                let baselineOK = baseline.allSatisfy { $0 == .normal }

                // Deselect one file.
                try await torrent.setFileSelection(indices: [deselectedIndex], enabled: false)

                // torrent_handle::prioritize_files() is an ASYNCHRONOUS call — the
                // torrent records the new priorities when the underlying disk job
                // completes (documented in LTSession.h; the frozen engine surface
                // exposes no file-priority alert to wait on). Poll for the write
                // instead of assuming it landed, so a write that never takes
                // effect fails here rather than passing vacuously.
                var expectedAfterDeselect = baseline
                expectedAfterDeselect[deselectedIndex] = .notDownloaded
                var afterDeselect = baseline
                var waited2 = 0.0
                while waited2 < 4 {
                    if let now = try? await torrent.filePriorities(),
                       now == expectedAfterDeselect {
                        afterDeselect = now
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited2 += 0.1
                }
                let deselectOK = afterDeselect == expectedAfterDeselect

                // Restore, and require the priorities to come back to the baseline
                // — this is what fails an implementation that clobbered files it
                // was never asked about.
                try await torrent.setFileSelection(indices: [deselectedIndex], enabled: true)
                var afterRestore = afterDeselect
                var waited3 = 0.0
                while waited3 < 4 {
                    if let now = try? await torrent.filePriorities(), now == baseline {
                        afterRestore = now
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited3 += 0.1
                }
                let restoreOK = afterRestore == baseline

                let prioritiesOK = baselineOK && deselectOK && restoreOK
                let wantedAfter = (try? await torrent.status())?.wantedSize ?? -1
                report(scenario, "priorities-roundtrip", passed: prioritiesOK,
                       detail: "baseline=\(baseline) "
                             + "afterDeselect[\(deselectedIndex)]=\(afterDeselect) "
                             + "expected=\(expectedAfterDeselect) "
                             + "afterRestore=\(afterRestore) "
                             + "wantedNow=\(wantedAfter) "
                             + "waitedS=\(String(format: "%.1f", waited2))"
                             + "+\(String(format: "%.1f", waited3))")
                ok = ok && prioritiesOK

                // ---- (3) piece-status ---------------------------------------------
                let pieces = try await torrent.pieceStatus()
                let countPiecesOK = pieces.pieceCount == expectedPieceCount
                let lengthOK = pieces.pieceLength == expectedPieceLength
                let bitmapOK = pieces.havePieces.count == pieces.pieceCount
                // Nothing has been downloaded, so no piece can be present.
                let absentOK = pieces.piecesPresent == 0
                let pieceOK = countPiecesOK && lengthOK && bitmapOK && absentOK
                report(scenario, "piece-status", passed: pieceOK,
                       detail: "pieceCount=\(pieces.pieceCount) expected=\(expectedPieceCount) "
                             + "pieceLength=\(pieces.pieceLength) "
                             + "expected=\(expectedPieceLength) "
                             + "bitmap=\(pieces.havePieces.count) "
                             + "present=\(pieces.piecesPresent)")
                ok = ok && pieceOK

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

    /// `peers` (piece 2h): the tracker list and the peer list report real facts.
    ///
    /// ## The tracker assertion — why a magnet `tr=` parameter
    ///
    /// The 2h spec asked for "the fixture's tracker list contains its announce
    /// URL", but `test/fixtures/test1.torrent` has NO `announce` key — verified
    /// independently for this scenario (neither the byte sequence `announce` nor
    /// `url-list` occurs anywhere in its 366 bytes) — and piece 2e chose it that
    /// way precisely so the suite stays network-independent. The alpine magnet
    /// used elsewhere carries only `xt=` and `dn=`, so its tracker list is
    /// legitimately empty too.
    ///
    /// The assertion is therefore made through a THIRD route: a magnet link
    /// carrying two `tr=` parameters on the reserved `.invalid` host. That works
    /// with no network and no new fixture, and it was verified in the vendored
    /// source @ f842b09 rather than assumed:
    ///  - `parse_magnet_uri` pushes every `tr=` value into
    ///    `add_torrent_params::trackers` plus a matching `tracker_tiers` entry
    ///    (src/magnet_uri.cpp:313-330), gated only by
    ///    `aux::is_valid_tracker_url` — an http/https/udp scheme and an
    ///    LDH-valid host (src/parse_url.cpp:253-273). `lt-selftest.invalid`
    ///    satisfies both.
    ///  - the torrent's constructor turns those into announce entries with
    ///    `source_magnet_link` and the parsed tier, with NO requirement that
    ///    metadata exist (src/torrent.cpp:397-412).
    ///  - `torrent_handle::trackers()` returns them (src/torrent_handle.cpp:1051).
    ///
    /// So the expected list is a deterministic fact about the STRING that was
    /// added, not about anything on the network. Nothing else can append to it
    /// either: `announce_entry::tracker_source::source_tex` is declared but has
    /// zero uses anywhere in `src/`, so this libtorrent never learns trackers
    /// from peers.
    ///
    /// `.invalid` is reserved (RFC 6761) and cannot resolve, so if libtorrent
    /// does attempt an announce in the background it fails instantly and locally
    /// rather than reaching a real tracker. Correction-note route (a) — a
    /// fixture with a genuine announce URL, e.g. `sample.torrent`'s
    /// `udp://tracker.opentracker.com` — would make the selftest talk to a real
    /// tracker, which is what the suite must not do.
    ///
    /// ## Three checks
    ///  1. `trackers` — the magnet's tracker list is EXACTLY the two `tr=` URLs
    ///     at tiers 0 and 1, in that order (libtorrent keeps its announce list
    ///     tier-ordered, src/tracker_list.cpp:70-95).
    ///  2. `tracker-list-empty` — `test1.torrent`, which has no announce key,
    ///     answers with an EMPTY list rather than nil or an invention. Paired
    ///     with check 1 the two are non-vacuous in both directions: an
    ///     implementation that always returns one list, or that always returns
    ///     none, fails one of them.
    ///  3. `peers-call-ok` — `peers()` succeeds for both torrents, and every
    ///     peer it does return has a well-formed record.
    ///
    /// ## DELIBERATE omissions, reported rather than papered over
    ///  - **No assertion requires a peer to exist.** Per the real-torrent
    ///    caveat (decisions.md) a torrent may have zero peers forever, so the
    ///    counts are printed as evidence and never asserted. What check 3 does
    ///    assert is that the call is answered rather than refused, and that any
    ///    peer present is well formed (an address that is empty or `host:port`,
    ///    progress in 0.0...1.0, non-negative rates, a non-empty flags string).
    ///    That sub-assertion is therefore conditional on a peer existing; it
    ///    cannot fail spuriously when the list is empty.
    ///  - **`TorrentTracker.state` is printed, not asserted.** Its value depends
    ///    on whether libtorrent has attempted an announce yet, and endpoints
    ///    (hence any message or error) are only created inside
    ///    `torrent::announce()` — so asserting a particular state would encode a
    ///    timing guess, the same trap 2f's `isActive` assertion and 2g's
    ///    `wantedSize` assertion hit. Both torrents are added paused here, which
    ///    makes the likely value the empty "not yet known" string, but "likely"
    ///    is not a fact and is not asserted.
    ///
    /// Threading: no @MainActor delivery is asserted, so this scenario uses the
    /// DispatchSemaphore bridge like session/addremove/status/files.
    private static func peersScenario(_ scenario: String) -> Bool {
        // The two trackers this scenario's magnet declares. Both live on the
        // reserved .invalid host so that a background announce attempt cannot
        // leave the machine.
        let trackerA = "http://lt-selftest.invalid/announce"
        let trackerB = "http://lt-selftest.invalid/announce2"
        // The alpine info-hash from plan.md step 5, so this scenario exercises
        // the same add path as `addremove` — plus the two tr= parameters.
        let magnet = "magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84"
            + "&dn=alpine-standard-3.24.1-x86_64.iso"
            + "&tr=" + trackerA
            + "&tr=" + trackerB

        guard let fixtureDir = ProcessInfo.processInfo.environment["LT_FIXTURE_DIR"] else {
            report(scenario, "fixture-dir", passed: false,
                   detail: "LT_FIXTURE_DIR not set — run via scripts/run-selftest.sh")
            return false
        }
        let fixtureURL = URL(fileURLWithPath: fixtureDir)
            .appendingPathComponent("test1.torrent")

        let engine = LibTorrentEngine()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-selftest-peers-\(UUID().uuidString)", isDirectory: true)

        let outcome = SyncFlag()
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            defer { semaphore.signal() }
            var ok = true
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let settings = SessionSettings(savePath: tempDir, resumeDirectory: tempDir)
                try await engine.start(settings: settings)

                // paused: true — everything asserted below comes from parsing the
                // magnet string and the .torrent file, not from announcing, so
                // there is no reason for this scenario to generate tracker
                // traffic for a URL it invented itself.
                let options = TorrentAddOptions(savePath: tempDir, paused: true)
                let magnetID = try await engine.addMagnet(link: magnet, options: options)
                guard let magnetTorrent = await engine.torrent(id: magnetID) else {
                    report(scenario, "execution", passed: false, detail: "magnet not visible")
                    ok = false
                    await engine.stop()
                    outcome.value = ok
                    return
                }
                let fixtureID = try await engine.addTorrent(
                    data: try Data(contentsOf: fixtureURL), options: options)
                guard let fixtureTorrent = await engine.torrent(id: fixtureID) else {
                    report(scenario, "execution", passed: false, detail: "fixture not visible")
                    ok = false
                    await engine.stop()
                    outcome.value = ok
                    return
                }

                // Each check owns its own do/catch: a query that THROWS must fail
                // its own named check, not abort the scenario under a generic
                // "execution" line. That keeps a broken implementation pointing at
                // the member that broke rather than at "the scenario failed".

                // ---- (1) trackers -------------------------------------------------
                do {
                    let magnetTrackers = try await magnetTorrent.trackers()
                    let urlsOK = magnetTrackers.map(\.announceURL) == [trackerA, trackerB]
                    let tiersOK = magnetTrackers.map(\.tier) == [0, 1]
                    let trackerOK = magnetTrackers.count == 2 && urlsOK && tiersOK
                    // Element detail built OUTSIDE the interpolations below: Swift's
                    // interpolation parser cannot nest one interpolation inside
                    // another (the piece-2g lesson).
                    let magnetTrackerText = magnetTrackers
                        .map { "\($0.announceURL)@tier\(String($0.tier)) state=\"\($0.state)\"" }
                        .joined(separator: " ")
                    let magnetURLText = magnetTrackers.map(\.announceURL).joined(separator: ",")
                    let magnetTierText = magnetTrackers
                        .map { String($0.tier) }.joined(separator: ",")
                    report(scenario, "trackers", passed: trackerOK,
                           detail: "id=\(magnetID) count=\(magnetTrackers.count) expected=2 "
                                 + "urls=[\(magnetURLText)] expected=[\(trackerA),\(trackerB)] "
                                 + "tiers=[\(magnetTierText)] expected=[0,1] "
                                 + "entries=[\(magnetTrackerText)]")
                    ok = ok && trackerOK
                } catch {
                    report(scenario, "trackers", passed: false,
                           detail: "id=\(magnetID) query threw: \(error)")
                    ok = false
                }

                // ---- (2) tracker-list-empty ---------------------------------------
                do {
                    let fixtureTrackers = try await fixtureTorrent.trackers()
                    let emptyOK = fixtureTrackers.isEmpty
                    let fixtureTrackerText = fixtureTrackers
                        .map { "\($0.announceURL)@tier\(String($0.tier))" }
                        .joined(separator: " ")
                    report(scenario, "tracker-list-empty", passed: emptyOK,
                           detail: "id=\(fixtureID) count=\(fixtureTrackers.count) expected=0 "
                                 + "fixture=test1.torrent has no announce key "
                                 + "entries=[\(fixtureTrackerText)]")
                    ok = ok && emptyOK
                } catch {
                    report(scenario, "tracker-list-empty", passed: false,
                           detail: "id=\(fixtureID) query threw: \(error)")
                    ok = false
                }

                // ---- (3) peers-call-ok --------------------------------------------
                // Both calls must be ANSWERED. Neither list is required to be
                // non-empty; the counts are evidence, not assertions.
                do {
                    let magnetPeers = try await magnetTorrent.peers()
                    let fixturePeers = try await fixtureTorrent.peers()
                    let allPeers = magnetPeers + fixturePeers
                    let peerSane = allPeers.allSatisfy { peer in
                        (peer.address.isEmpty || peer.address.contains(":"))
                            && (0.0...1.0).contains(peer.progress)
                            && peer.downloadRate >= 0
                            && peer.uploadRate >= 0
                            && !peer.flags.isEmpty
                    }
                    let peerText = allPeers
                        .map { "\($0.address) client=\"\($0.client)\" flags=\($0.flags) progress=\($0.progress)" }
                        .joined(separator: " ")
                    report(scenario, "peers-call-ok", passed: peerSane,
                           detail: "magnetListed=\(magnetPeers.count) fixtureListed=\(fixturePeers.count) "
                                 + "wellFormed=\(peerSane) peers=[\(peerText)]")
                    ok = ok && peerSane
                } catch {
                    report(scenario, "peers-call-ok", passed: false,
                           detail: "query threw: \(error)")
                    ok = false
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