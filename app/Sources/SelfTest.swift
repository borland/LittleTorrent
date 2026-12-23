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

    /// `session` (piece 2c): the bridge chain works — libtorrent's version is
    /// reachable through Swift -> Obj-C++ -> libtorrent and equals the pinned
    /// four-component string 2.1.3.0.
    private static func sessionScenario(_ scenario: String) -> Bool {
        // SmokeBridge.libtorrentVersion is nullability-annotated (piece 2c), so
        // this imports into Swift as String, not String?.
        let version = SmokeBridge.libtorrentVersion()
        let expected = "2.1.3.0"
        report(scenario, "version", passed: version == expected, detail: version)
        return version == expected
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