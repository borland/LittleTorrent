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
        "limits": limitsScenario,
        "resume": resumeScenario,
        "appenv": appenvScenario,
        "viewmodel": viewmodelScenario,
        "uistate": uistateScenario,
        "deletefiles": deletefilesScenario,
        "scripting": scriptingScenario,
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
    private static func limitsScenario(_ scenario: String) -> Bool {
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
    private static func resumeScenario(_ scenario: String) -> Bool {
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
                    let blobOK = !blob.isEmpty && hasName && hasPriority
                    let waitText = seconds(waited) + "+" + seconds(waited2)
                    report(scenario, "blob-nonempty", passed: blobOK,
                           detail: "id=\(torrentID) bytes=\(blob.count) "
                                 + "nameFragment(\(nameFragment))=\(hasName) "
                                 + "priorityFragment(\(priorityKeyFragment))=\(hasPriority) "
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
    private static func appenvScenario(_ scenario: String) -> Bool {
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
    private static func viewmodelScenario(_ scenario: String) -> Bool {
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
    /// Checks:
    ///  1. `progress-text` — the fresh row (state `nil`) has NO enablement
    ///     (startEnabled/stopEnabled both false: nil means "not enabled yet",
    ///     NOT "paused" — 3b's raw-fact note). After a bounded-poll refresh
    ///     OBSERVES a state, the row's progressText == "0.0%" (printed). The
    ///     assertion binds to the observed row, not the fresh one — a
    ///     formatter checked against the initial 0.0 would pass without any
    ///     refresh at all.
    ///  2. `formatters` — pure unit checks (no engine involved):
    ///     progressText(0.0 / 0.4242 / 1.0) -> the three decided strings
    ///     (0.4242 is the non-trivial value: a rounding-blind or
    ///     scale-blind formatter fails here and only here); displayName
    ///     fallback (empty -> "Fetching metadata…", non-empty passes
    ///     through); stateLabel for ALL nine states; the row-extension
    ///     wiring re-checked at 0.4242 (a wiring mutation that ignores or
    ///     double-scales progress fails where progress 0.0 cannot tell);
    ///     and the `.queued` enablement of decision 7 (Start available,
    ///     Stop not — `.queued` is not active).
    ///  3. `stop-paused` — baseline first: the observed state must NOT be
    ///     `.paused`, or "stop -> .paused" would be a no-op on an already
    ///     paused torrent (a fresh torrent reads `.queued`: paused &&
    ///     autoManaged — never `.paused`). Then `stop(id)`
    ///     (setAutoManage(false)+pause, in that order — the 2i pattern) ->
    ///     bounded poll -> state `.paused`, startEnabled true, stopEnabled
    ///     false (BOTH directions asserted, so a hardcoded-enablement
    ///     mutation cannot pass).
    ///  4. `start-active` — `start(id)` (resume; auto-manage is already
    ///     cleared by stop, so per 2i the queue manager cannot interfere and
    ///     the resume is deterministic) -> bounded poll -> `state.isActive`
    ///     — asserting isActive, NOT a specific state (the default_flags
    ///     window burned 2f/2i: .downloading/.queued/.checking are all
    ///     acceptable); enablement flips (startEnabled false, stopEnabled
    ///     true — the other direction of both).
    ///  5. `polling-smoke` — startPolling()/stopPolling() execute and the
    ///     list survives a 1.5 s pump window with the timer running.
    ///     CRASH-SAFETY ONLY: the timer is GUI-only sugar (spec), so its
    ///     timing is deliberately NOT asserted — a mutation that never
    ///     starts the timer cannot fail this check (documented, not hidden).
    ///  6. `unknown-id-throws` — (piece 3f, folding in 3c's gate)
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
    private static func uistateScenario(_ scenario: String) -> Bool {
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

                // ---- (2) formatters ---------------------------------------------
                // Pure unit checks — no engine, no window. Every asserted value
                // is printed on PASS (step-2 pass/fail discipline).
                let p0 = RowPresentation.progressText(0.0)
                let p4242 = RowPresentation.progressText(0.4242)
                let p1 = RowPresentation.progressText(1.0)
                let emptyName = RowPresentation.displayName("")
                let realName = RowPresentation.displayName("test1")
                let labelChecks: [(TorrentState, String)] = [
                    (.paused, "Paused"),
                    (.checking, "Checking"),
                    (.checkingResumeData, "Checking resume data"),
                    (.fetchingMetadata, "Fetching metadata"),
                    (.queued, "Queued"),
                    (.downloading, "Downloading"),
                    (.seeding, "Seeding"),
                    (.allocating, "Allocating"),
                    (.moving, "Moving"),
                ]
                // Row-extension wiring at the NON-trivial value: progress 0.0
                // cannot distinguish correct wiring from a mutation that
                // ignores progress or double-scales.
                let wiringRow = TorrentRow(id: "wiring-probe", name: "test1",
                                           progress: 0.4242, state: .downloading)
                let wiringText = wiringRow.progressText
                // Decision 7: `.queued` is not active, so a freshly added
                // torrent shows Start as the available action.
                let queuedRow = TorrentRow(id: "queued-probe", name: "test1",
                                           progress: 0.0, state: .queued)
                let queuedStartEnabled = queuedRow.startEnabled
                let queuedStopEnabled = queuedRow.stopEnabled

                var fmtProblems: [String] = []
                if p0 != "0.0%" { fmtProblems.append("progressText(0.0)=[\(p0)] want [0.0%]") }
                if p4242 != "42.4%" { fmtProblems.append("progressText(0.4242)=[\(p4242)] want [42.4%]") }
                if p1 != "100.0%" { fmtProblems.append("progressText(1.0)=[\(p1)] want [100.0%]") }
                if emptyName != "Fetching metadata…" {
                    fmtProblems.append("displayName(empty)=[\(emptyName)] want [Fetching metadata…]")
                }
                if realName != "test1" { fmtProblems.append("displayName(test1)=[\(realName)] want [test1]") }
                for (state, want) in labelChecks {
                    let got = RowPresentation.stateLabel(state)
                    if got != want { fmtProblems.append("stateLabel=\(got) want [\(want)]") }
                }
                if wiringText != "42.4%" {
                    fmtProblems.append("row.progressText(0.4242)=[\(wiringText)] want [42.4%]")
                }
                if !queuedStartEnabled { fmtProblems.append("queued.startEnabled=false want true") }
                if queuedStopEnabled { fmtProblems.append("queued.stopEnabled=true want false") }
                let formattersOK = fmtProblems.isEmpty
                let labelText = labelChecks.map { RowPresentation.stateLabel($0.0) }
                    .joined(separator: "/")
                let queuedStartText = boolText(queuedStartEnabled)
                let queuedStopText = boolText(queuedStopEnabled)
                report(scenario, "formatters", passed: formattersOK,
                       detail: formattersOK
                           ? "progressText=\(p0)/\(p4242)/\(p1) "
                             + "name=[\(emptyName)]/[\(realName)] labels=\(labelText) "
                             + "wiring(0.4242)=[\(wiringText)] "
                             + "queuedStart=\(queuedStartText) queuedStop=\(queuedStopText)"
                           : fmtProblems.joined(separator: "; "))
                ok = ok && formattersOK

                // ---- (3) stop-paused ---------------------------------------------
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

                // ---- (4) start-active ---------------------------------------------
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

                // ---- (5) polling-smoke -------------------------------------------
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

                // ---- (6) unknown-id-throws -------------------------------------------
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

    /// `deletefiles` (piece 3d): `removeTorrent(id:deleteFiles:)` semantics
    /// proven end to end — the view-model pass-through AND the on-disk
    /// effect, network-independent, against the real LibTorrentEngine with a
    /// temp save dir.
    ///
    /// 🔴 CORRECTION to the carry-forward facts (found by this scenario's
    /// first run, then confirmed in source): the claim "v1 paths carry no
    /// torrent-name prefix (2g)" is FALSE for `file_storage` layout paths.
    /// torrent_info.cpp's v1 decoder (`extract_files` -> `extract_single_file`,
    /// top_level=false) starts `path = root_dir` — the torrent's `name` — and
    /// appends each path element, so a v1 multi-file torrent's layout paths
    /// ARE prefixed with the torrent name, exactly like v2. The runtime
    /// `files()` output confirms it: test1's layout is
    /// `test1/a,test1/b,test1/c,test1/d`. (Also corrected: the fixture's
    /// file names are `a`,`b`,`c`,`d` — the decomposition's
    /// `bee`/`cee`/`dee` is a bencode misreading; sizes 51200/18/19/53248
    /// are right.) The scenario is built on the REAL layout, and the first
    /// run's failure is itself evidence for the semantics: the delete acted
    /// strictly on layout paths and left the (mis-placed) root files alone.
    ///
    /// libtorrent semantics verified from source BEFORE writing any assertion
    /// (the piece's precondition — quoted, not inherited):
    ///  - session_handle.hpp:780-782 documents the flag: "delete the files
    ///    belonging to the torrent from disk. including the part-file, if
    ///    there is one" (`session_handle::delete_files = 0_bit`);
    ///  - session_impl.cpp:5864-5880 `remove_torrent_impl` calls
    ///    `t.delete_files(options)` when the flag is set;
    ///  - torrent.cpp:10267+ `torrent::delete_files` hands the storage to
    ///    the disk thread (`async_delete_files`) — deletion is
    ///    ASYNCHRONOUS: the engine's removeTorrent returning does NOT mean
    ///    the files are gone yet, so the assertions below bounded-poll for
    ///    the on-disk effect instead of checking once;
    ///  - storage_utils.cpp:290-348 `aux::delete_files` is the actual
    ///    semantic: for EVERY file in the torrent's file_storage layout it
    ///    removes `combine_path(save_path, fs.file_path(i))`, then the
    ///    torrent's subdirectories, then the part-file — UNCONDITIONALLY,
    ///    with no "was it downloaded?" check (`delete_one_file` clears
    ///    ENOENT). So for a torrent whose data was never downloaded, the
    ///    flag still deletes exactly "the files matching the torrent's
    ///    layout that exist under the save path" — which is what this
    ///    scenario proves on disk with pre-created fixture files. (The
    ///    session_handle.hpp:814-816 prose says "all the files downloaded
    ///    by this torrent"; the implementation is broader and unconditional,
    ///    and the scenario is built on the implementation.)
    ///
    /// Checks:
    ///  1. `setup-files-present` — all seven fixture-layout files exist at
    ///     their spec paths with the exact fixture sizes BEFORE either
    ///     remove (the spec-mandated anti-vacuity check: "gone" and "kept"
    ///     are both meaningless if nothing was ever there). The save-dir
    ///     listing AND both torrents' `files()` layout names are printed —
    ///     the v2 prefix question (2g) is settled by libtorrent's own view
    ///     of the layout, not by assumption.
    ///  2. `stopped-paused` — both torrents stopped THROUGH THE VIEW MODEL
    ///     (`stop(id)` = setAutoManage(false)+pause, the 2i/3c pattern)
    ///     reach `.paused` within the bound — the stop is verified, not
    ///     assumed, before the removes.
    ///  3. `delete-true-removes` — remove test1 through the view model with
    ///     deleteFiles: true: row gone, session entry gone, and its four
    ///     pre-created files GONE within the bounded poll (per-file
    ///     existence evidence printed). multifile's files must be untouched
    ///     by the OTHER torrent's deletion (shared save dir).
    ///  4. `delete-false-keeps` — remove multifile through the view model
    ///     with deleteFiles: false: row gone, session empty, and its three
    ///     pre-created files (at the `identical/`-prefixed paths) STILL present with
    ///     exact sizes after a 1 s stability window (a late async delete
    ///     would be caught), existence evidence printed.
    ///
    /// Threading: the `waitForMainActorFlag` pattern (2f) — the @MainActor
    /// view model and engine event delivery need the pumped run loop.
    /// Timing budget (re-checked per 3b/3c's margin warnings): stop-poll 4 s
    /// + delete-poll 4 s + 1 s stability = 9 s worst case, plus engine
    /// start/adds — under the 15 s scenario timeout and the 20 s watchdog.
    private static func deletefilesScenario(_ scenario: String) -> Bool {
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
            .appendingPathComponent("lt-selftest-deletefiles-\(UUID().uuidString)", isDirectory: true)

        // The seven fixture-layout files with their fixture sizes — at the
        // REAL layout paths (see the correction note above): BOTH fixtures'
        // layout paths carry the torrent-name prefix (v1 included). The
        // printed files() layout and save-dir listing below settle the shape
        // with libtorrent's own view, not assumption.
        let test1Files: [(String, Int)] = [
            ("test1/a", 51200), ("test1/b", 18), ("test1/c", 19), ("test1/d", 53248),
        ]
        let multiFiles: [(String, Int)] = [
            ("identical/a", 65536), ("identical/b", 65536), ("identical/c", 65536),
        ]

        let scenarioFinished = SyncFlag()
        let outcome = SyncFlag()

        Task {
            defer { scenarioFinished.value = true }
            var ok = true
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                // Pre-create the fixture-layout files BEFORE the adds and
                // removes (contents are irrelevant — the torrents are paused
                // and never check; the SIZES are the evidence).
                for (rel, size) in test1Files + multiFiles {
                    let url = tempDir.appendingPathComponent(rel)
                    try FileManager.default.createDirectory(
                        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(repeating: 0x41, count: size).write(to: url)
                }

                let settings = SessionSettings(savePath: tempDir, resumeDirectory: tempDir)
                try await engine.start(settings: settings)

                // The driving Task is NOT main-actor isolated (it runs on the
                // cooperative pool while the main thread pumps the run loop),
                // so every view-model access — including the isolated init —
                // is awaited across the main-actor boundary.
                let vm = await TorrentListViewModel(engine: engine, savePath: tempDir)
                await vm.attach()

                // Both adds THROUGH THE VIEW MODEL — the pass-through under
                // test is the remove's, but the adds exercise the same
                // injected-savePath plumbing the fixtures depend on.
                let id1 = try await vm.add(torrentData: Data(contentsOf: fileFixtureURL))
                let id2 = try await vm.add(torrentData: Data(contentsOf: multiFixtureURL))

                // ---- (1) setup-files-present -------------------------------------
                // Anti-vacuity: every file asserted below must EXIST (with the
                // exact fixture size) before either remove.
                var problems: [String] = []
                var presentLabels: [String] = []
                for (rel, size) in test1Files + multiFiles {
                    let url = tempDir.appendingPathComponent(rel)
                    let label = existenceLabel(url)
                    presentLabels.append("\(rel)=\(label)")
                    let actual = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                    if actual != size {
                        problems.append("\(rel)=[\(label)] want \(size)B")
                    }
                }
                let setupOK = problems.isEmpty
                // libtorrent's own view of each layout — the exact relative
                // paths aux::delete_files will act on (files() maps
                // fs.file_path(index), LTSession.mm). Printed, and the v2
                // prefix is thereby settled by evidence, not assumption.
                let torrent1 = await engine.torrent(id: id1)
                let layout1 = (try? await torrent1?.files())?.map { $0.name } ?? ["<query failed>"]
                let torrent2 = await engine.torrent(id: id2)
                let layout2 = (try? await torrent2?.files())?.map { $0.name } ?? ["<query failed>"]
                let setupListing = saveDirListing(tempDir)
                let layout1Text = layout1.joined(separator: ",")
                let layout2Text = layout2.joined(separator: ",")
                let presentText = presentLabels.joined(separator: " ")
                let problemText = problems.joined(separator: "; ")
                report(scenario, "setup-files-present", passed: setupOK,
                       detail: "saveDir=\(tempDir.path) files=[\(presentText)] "
                             + "test1Layout=[\(layout1Text)] "
                             + "multifileLayout=[\(layout2Text)] "
                             + "saveDirListing=[\(setupListing)]"
                             + (setupOK ? "" : " problems=[\(problemText)]"))
                ok = ok && setupOK

                // ---- (2) stopped-paused -------------------------------------------
                // Both stopped THROUGH THE VIEW MODEL, then verified via
                // bounded polls — the stop is observed, not assumed (a fresh
                // torrent reads .queued; .paused requires the
                // setAutoManage(false)+pause pattern, 2i/3c).
                try await vm.stop(id: id1)
                try await vm.stop(id: id2)
                var stopped1 = false
                var stopped2 = false
                var state1Text = "nil"
                var state2Text = "nil"
                var waited = 0.0
                while waited < 4 {
                    await vm.refreshStatuses()
                    let rowsNow = await vm.rows
                    let s1 = rowsNow.first(where: { $0.id == id1 })?.state
                    let s2 = rowsNow.first(where: { $0.id == id2 })?.state
                    state1Text = s1.map(stateName) ?? "nil"
                    state2Text = s2.map(stateName) ?? "nil"
                    stopped1 = s1 == .paused
                    stopped2 = s2 == .paused
                    if stopped1 && stopped2 { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited += 0.1
                }
                let stopOK = stopped1 && stopped2
                report(scenario, "stopped-paused", passed: stopOK,
                       detail: "id1=\(id1) state=\(state1Text) id2=\(id2) state=\(state2Text) "
                             + "want paused/paused waitedS=\(seconds(waited))")
                ok = ok && stopOK

                // ---- (3) delete-true-removes --------------------------------------
                // The row must exist BEFORE the remove, or "row gone" proves
                // nothing. File deletion is asynchronous on libtorrent's disk
                // threads (torrent.cpp delete_files -> async_delete_files), so
                // the effect is bounded-pollled, not checked once.
                let rowsBeforeDel = await vm.rows
                let row1Before = rowsBeforeDel.contains { $0.id == id1 }
                try await vm.remove(id: id1, deleteFiles: true)
                let rowsAfterDel = await vm.rows
                let row1Gone = !rowsAfterDel.contains { $0.id == id1 }
                let session1Gone = await engine.torrent(id: id1) == nil
                var filesGone = false
                var perFileText = ""
                var waited2 = 0.0
                while waited2 < 4 {
                    let labels = test1Files.map { (rel, _) -> String in
                        let url = tempDir.appendingPathComponent(rel)
                        return "\(rel)=\(existenceLabel(url))"
                    }
                    perFileText = labels.joined(separator: " ")
                    filesGone = test1Files.allSatisfy {
                        !FileManager.default.fileExists(
                            atPath: tempDir.appendingPathComponent($0.0).path)
                    }
                    if filesGone { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    waited2 += 0.1
                }
                // The OTHER torrent's files share the save dir and must be
                // untouched by this torrent's deletion.
                let siblingIntact = multiFiles.allSatisfy {
                    FileManager.default.fileExists(
                        atPath: tempDir.appendingPathComponent($0.0).path)
                }
                let delTrueOK = row1Before && row1Gone && session1Gone
                    && filesGone && siblingIntact
                let delListing = saveDirListing(tempDir)
                report(scenario, "delete-true-removes", passed: delTrueOK,
                       detail: "id=\(id1) rowBefore=\(row1Before) expected=true "
                             + "rowGone=\(row1Gone) expected=true "
                             + "sessionGone=\(session1Gone) expected=true "
                             + "filesGone=\(filesGone) expected=true "
                             + "siblingFilesIntact=\(siblingIntact) expected=true "
                             + "test1Files=[\(perFileText)] "
                             + "saveDirAfter=[\(delListing)] waitedS=\(seconds(waited2))")
                ok = ok && delTrueOK

                // ---- (4) delete-false-keeps ---------------------------------------
                // Same pass-through, other direction: the flag off must leave
                // the data in place. A 1 s stability window before the final
                // existence check catches any (wrongly triggered) late async
                // delete; exact sizes are re-asserted, so the check is
                // path-strict AND content-strict.
                let rowsBeforeKeep = await vm.rows
                let row2Before = rowsBeforeKeep.contains { $0.id == id2 }
                try await vm.remove(id: id2, deleteFiles: false)
                let rowsAfterKeep = await vm.rows
                let row2Gone = !rowsAfterKeep.contains { $0.id == id2 }
                let sessionEmpty = await engine.torrents().count == 0
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                var keepLabels: [String] = []
                var allKept = true
                for (rel, size) in multiFiles {
                    let url = tempDir.appendingPathComponent(rel)
                    let label = existenceLabel(url)
                    keepLabels.append("\(rel)=\(label)")
                    let actual = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                    if actual != size { allKept = false }
                }
                let keepOK = row2Before && row2Gone && sessionEmpty && allKept
                let keepText = keepLabels.joined(separator: " ")
                let keepListing = saveDirListing(tempDir)
                report(scenario, "delete-false-keeps", passed: keepOK,
                       detail: "id=\(id2) rowBefore=\(row2Before) expected=true "
                             + "rowGone=\(row2Gone) expected=true "
                             + "sessionEmpty=\(sessionEmpty) expected=true "
                             + "filesKept=\(allKept) expected=true "
                             + "multiFiles=[\(keepText)] "
                             + "saveDirAfter=[\(keepListing)]")
                ok = ok && keepOK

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
    private static func scriptingScenario(_ scenario: String) -> Bool {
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

    // MARK: - Piece 2i scenario helpers

    /// Result of one queue-move verification.
    private struct QueueCheck {
        let passed: Bool
        let detail: String
    }

    /// Reads a torrent's status until `predicate` holds, or the bound expires.
    ///
    /// Returns the LAST observed snapshot when the predicate never held, so a
    /// FAIL line can show what was actually seen rather than just "no". The
    /// bound matters: a mutator that never lands must fail here, not pass.
    private static func pollStatus(
        _ torrent: any Torrent,
        until predicate: (TorrentStatus) -> Bool,
        timeout: TimeInterval = 4
    ) async -> (status: TorrentStatus?, waited: Double) {
        var waited = 0.0
        while waited < timeout {
            if let status = try? await torrent.status(), predicate(status) {
                return (status, waited)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            waited += 0.1
        }
        return (try? await torrent.status(), waited)
    }

    private static func pollStatusPair(
        _ first: any Torrent, _ second: any Torrent,
        firstExpected: Int, secondExpected: Int
    ) async -> QueueCheck {
        let a = await pollStatus(first, until: { $0.queuePosition == firstExpected })
        let b = await pollStatus(second, until: { $0.queuePosition == secondExpected })
        return queueCheck(a.status, b.status,
                          firstExpected: firstExpected, secondExpected: secondExpected,
                          waited: a.waited + b.waited)
    }

    /// Runs one queue mutation, then requires BOTH torrents to land on the
    /// expected slots. The mutation's own throw fails the check under its name
    /// rather than aborting the scenario.
    private static func applyAndVerify(
        _ first: any Torrent, _ second: any Torrent, _ label: String,
        firstExpected: Int, secondExpected: Int,
        _ mutation: () async throws -> Void
    ) async -> QueueCheck {
        do {
            try await mutation()
        } catch {
            return QueueCheck(passed: false,
                              detail: "\(label) threw: \(error)")
        }
        let a = await pollStatus(first, until: { $0.queuePosition == firstExpected })
        let b = await pollStatus(second, until: { $0.queuePosition == secondExpected })
        return queueCheck(a.status, b.status,
                          firstExpected: firstExpected, secondExpected: secondExpected,
                          waited: a.waited + b.waited)
    }

    private static func queueCheck(
        _ a: TorrentStatus?, _ b: TorrentStatus?,
        firstExpected: Int, secondExpected: Int, waited: Double
    ) -> QueueCheck {
        let gotFirst = a?.queuePosition ?? -99
        let gotSecond = b?.queuePosition ?? -99
        let passed = gotFirst == firstExpected && gotSecond == secondExpected
        let got = "[\(gotFirst),\(gotSecond)]"
        let want = "[\(firstExpected),\(secondExpected)]"
        let waitedText = seconds(waited)
        return QueueCheck(
            passed: passed,
            detail: "pos\(got) want\(want) waitedS=\(waitedText)")
    }

    /// Polls both global limits until `expect` is observed at both, or the
    /// bound expires.
    private static func pollGlobalLimit(
        _ engine: LibTorrentEngine, expect: Int?, timeout: TimeInterval = 4
    ) async -> (down: Int?, up: Int?, waited: Double) {
        var waited = 0.0
        while waited < timeout {
            let down = await engine.globalDownloadLimit()
            let up = await engine.globalUploadLimit()
            if down == expect && up == expect {
                return (down, up, waited)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            waited += 0.1
        }
        return (await engine.globalDownloadLimit(),
                await engine.globalUploadLimit(), waited)
    }

    /// Polls both per-torrent limits until `expect` is observed at both, or the
    /// bound expires. A throwing query is reported as "did not settle".
    private static func pollTorrentLimit(
        _ torrent: any Torrent, expect: Int?, timeout: TimeInterval = 4
    ) async -> (down: Int?, up: Int?, waited: Double) {
        var waited = 0.0
        while waited < timeout {
            let down = try? await torrent.downloadLimit()
            let up = try? await torrent.uploadLimit()
            if down == expect && up == expect {
                return (down, up, waited)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
            waited += 0.1
        }
        return (try? await torrent.downloadLimit(),
                try? await torrent.uploadLimit(), waited)
    }

    /// Renders an optional limit for a PASS line. Built outside the caller's
    /// interpolation: Swift cannot nest one interpolation inside another.
    private static func text(_ value: Int?) -> String {
        value.map(String.init) ?? "nil"
    }

    /// Renders an optional Bool for a PASS line. Deliberately does NOT use
    /// `String.init(Bool)` / `.map(String.init)`: that overload resolution
    /// times out the type-checker when written inside an interpolation
    /// (observed in piece 3c's first build).
    private static func boolText(_ value: Bool?) -> String {
        value.map { $0 ? "true" : "false" } ?? "nil"
    }

    private static func seconds(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    /// File-existence evidence for one path: "exists(<size>B)" or "ABSENT".
    /// Used by the `deletefiles` PASS lines (piece 3d), which must print what
    /// is actually on disk, not just an "ok".
    private static func existenceLabel(_ url: URL) -> String {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            return "exists(\(size)B)"
        }
        return FileManager.default.fileExists(atPath: url.path) ? "exists" : "ABSENT"
    }

    /// One-line listing of a directory (files with sizes, subdirectories
    /// one level deep) — printed evidence for the `deletefiles` checks
    /// (piece 3d), so the on-disk shape is visible in the output rather
    /// than assumed.
    private static func saveDirListing(_ dir: URL) -> String {
        let fm = FileManager.default
        let entries = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
        guard !entries.isEmpty else { return "<empty>" }
        var parts: [String] = []
        for entry in entries {
            let url = dir.appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let sub = ((try? fm.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
                if sub.isEmpty {
                    parts.append("\(entry)/<empty>")
                } else {
                    for s in sub { parts.append("\(entry)/\(s)") }
                }
            } else {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1
                parts.append("\(entry)=\(size)B")
            }
        }
        return parts.isEmpty ? "<empty>" : parts.joined(separator: " ")
    }

    /// Joins two elapsed times for a PASS line. Concatenating two formatted
    /// numbers directly renders "0.00.0", which reads as a typo.
    private static func joinedWait(_ a: String, _ b: String) -> String {
        a + "+" + b
    }

    /// Prints a state by name so a PASS line shows the transition rather than
    /// just "ok". Exhaustive over the frozen `TorrentState` plus a `default:`
    /// for version drift.
    private static func stateName(_ state: TorrentState) -> String {
        switch state {
        case .paused: return "paused"
        case .checking: return "checking"
        case .checkingResumeData: return "checkingResumeData"
        case .fetchingMetadata: return "fetchingMetadata"
        case .queued: return "queued"
        case .downloading: return "downloading"
        case .seeding: return "seeding"
        case .allocating: return "allocating"
        case .moving: return "moving"
        }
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