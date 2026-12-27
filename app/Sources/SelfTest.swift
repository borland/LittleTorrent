import Foundation

// Headless selftest harness.
//
// When the environment variable LT_SELFTEST=<scenario> is set, LittleTorrentApp's
// init calls SelfTest.run(scenario:) instead of entering the GUI. Each scenario
// prints "SELFTEST[<scenario>]: PASS <check>" / "FAIL <check>" lines to stdout
// and the process exits 0 only if every check in the scenario passed.
//
// scripts/run-selftest.sh drives this and additionally requires a positive
// "SELFTEST[<scenario>]: PASS" line in the output, so a scenario that silently
// no-ops cannot pass.
//
// The registry once held 16 scenarios; the pure-logic ones moved to XCTest
// (app/Tests/), the real-engine facts they proved were folded into the
// scenarios below, and a few bridge surfaces with no app caller were dropped
// with their scenarios (peers()/trackers(), files()' file-count leg, the
// per-torrent speed-limit / queue-position surface). What remains is exactly
// what NEEDS the real app process / real libtorrent / real AE dispatch:
//  - session:    bridge statics (version, capabilities) + real start/stop +
//                queue-limits construction/live/enforcement/promotion;
//  - addremove:  real magnet/file add + status-snapshot facts + the
//                deleteFiles:false keep-files leg + real remove + the
//                ".part" naming legs;
//  - alerts:     the real alert loop delivering events on the main actor;
//  - resume:     fastresume blobs, blob consumption, session-state writes;
//  - scriptingeA: the AE surface end to end (bootstrap, list/stop/start/
//                remove/delete-files, the error envelope);
//  - library:    quit/restart persistence across a real engine rebuild.
//
// PASS lines print the asserted values, not just "ok" — a semantically wrong
// value should be visible in the output.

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
        "alerts": alertsScenario,
        "resume": resumeScenario,
        "scriptingeA": scriptingeAScenario,
        "library": libraryScenario,
    ]

    // New scenarios do NOT go in this file. Put each new scenario in the
    // functional sub-file matching what it tests — SelfTestEngine /
    // SelfTestAppLayer / SelfTestScripting — as an `extension SelfTest`, and
    // register its name in the registry table above. This file holds the
    // harness only: entry point, registry, and shared helpers.
    //
    // Before adding a scenario, ask whether it is unit-expressible:
    // pure-logic scenarios live in app/Tests/ (FakeEngine doubles) because
    // slow selftest iteration slows everything else down. A scenario earns
    // its place here only by needing the real app process, the real
    // libtorrent, or the real AE dispatch.

    // MARK: - Shared scenario helpers

    /// Renders an optional Bool for a PASS line. Deliberately does NOT use
    /// `String.init(Bool)` / `.map(String.init)`: that overload resolution
    /// times out the type-checker when written inside an interpolation.
    static func boolText(_ value: Bool?) -> String {
        value.map { $0 ? "true" : "false" } ?? "nil"
    }

    static func seconds(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    /// File-existence evidence for one path: "exists(<size>B)" or "ABSENT".
    /// Printed by the delete-files and ".part"-naming legs' PASS lines,
    /// which must show what is actually on disk, not just an "ok".
    ///
    /// `fileExists` is checked FIRST on purpose: `URL.resourceValues(forKeys:)`
    /// can hand back a STALE cached size for a path deleted microseconds ago
    /// (reproduced on Darwin 27.3: `removeItem` then `resourceValues` still
    /// reports the old fileSize while `fileExists` says false), which would
    /// print "exists(<size>B)" for a file that is not there. The ".part"
    /// legs label immediately after their deletes, so they hit exactly this
    /// and their evidence must not contradict their own verdicts.
    static func existenceLabel(_ url: URL) -> String {
        guard FileManager.default.fileExists(atPath: url.path) else { return "ABSENT" }
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            return "exists(\(size)B)"
        }
        return "exists"
    }

    /// One-line listing of a directory (files with sizes, subdirectories
    /// one level deep) — printed evidence for the `scriptingeA` delete-files
    /// check, so the on-disk shape is visible in the output rather than assumed.
    static func saveDirListing(_ dir: URL) -> String {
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

    /// Normalizes a save path for comparison: resolves symlinks (TMPDIR sits
    /// under /var, itself a symlink to /private/var — libtorrent may echo
    /// either form) and strips any trailing separator. BOTH sides of every
    /// save-path assertion go through this, so the comparison doesn't depend
    /// on libtorrent's path-echo quirks.
    static func normalizedSavePath(_ url: URL) -> String {
        var path = url.resolvingSymlinksInPath().standardizedFileURL.path
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    /// Prints a state by name so a PASS line shows the transition rather than
    /// just "ok".
    static func stateName(_ state: TorrentState) -> String {
        switch state {
        case .paused: return "paused"
        case .stopped: return "stopped"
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
    /// This is why the `alerts` scenario cannot reuse the
    /// `DispatchSemaphore.wait()` pattern the other scenarios use: a semaphore
    /// parks the main thread, which makes main-actor delivery impossible, so
    /// the scenario could never observe an event and would fail for the wrong
    /// reason.
    static func waitForMainActorFlag(_ flag: SyncFlag, timeout: TimeInterval) -> Bool {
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
    /// `session`/`addremove`/`resume` scenarios read it after a semaphore's
    /// happens-before edge; `alerts` polls it from the main thread while the
    /// driving Task writes it from the cooperative pool, where there is no
    /// such edge.
    final class SyncFlag: @unchecked Sendable {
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

    static func capabilityDetail(_ caps: EngineCapabilities) -> String {
        "dht=\(caps.contains(.dht)) "
            + "peerEncryptionMSEPE=\(caps.contains(.peerEncryptionMSEPE)) "
            + "httpsTrackers=\(caps.contains(.httpsTrackers))"
    }

    // MARK: - Reporting

    /// Prints one "SELFTEST[<scenario>]: PASS|FAIL <check> <detail>" line and
    /// flushes stdout — the process exits right after, and a pipe would
    /// otherwise buffer the output.
    static func report(_ scenario: String, _ check: String, passed: Bool, detail: String) {
        let suffix = detail.isEmpty ? "" : " \(detail)"
        print("SELFTEST[\(scenario)]: \(passed ? "PASS" : "FAIL") \(check)\(suffix)")
        fflush(stdout)
    }

    static func finish(passed: Bool) -> Never {
        fflush(stdout)
        exit(passed ? 0 : 1)
    }
}