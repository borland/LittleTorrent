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