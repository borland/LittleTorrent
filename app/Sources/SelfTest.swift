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
// breakdown.md).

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

    /// Reference-type flag: lets the scenario's Task closure record its outcome
    /// without capturing a mutable local (which strict concurrency forbids).
    /// Written on the cooperative-pool thread, read on the main thread after
    /// the semaphore's happens-before edge.
    private final class SyncFlag: @unchecked Sendable {
        var value = false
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