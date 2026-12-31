import Foundation

// Headless selftest harness. LT_SELFTEST=<scenario> routes app launch
// here instead of the GUI. Each scenario prints PASS/FAIL lines per
// check; the process exits 0 only if every check passed. scripts/run-selftest.sh
// also requires a positive PASS line, so a scenario that silently no-ops
// cannot pass. Only scenarios that genuinely need the real app process,
// real libtorrent, or real AE dispatch live here; pure-logic scenarios are
// in app/Tests/. PASS lines print asserted values so a wrong value is
// visible in the output.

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

    // New scenarios go in the sub-file matching what they test
    // (SelfTestEngine / SelfTestAppLayer / SelfTestScripting) and are
    // registered in the table above. A scenario belongs here only if it
    // needs the real app process, real libtorrent, or real AE dispatch.

    // MARK: - Shared scenario helpers

    /// Deliberately avoids `String.init(Bool)` inside interpolations:
    /// that overload resolution times out the type-checker.
    static func boolText(_ value: Bool?) -> String {
        value.map { $0 ? "true" : "false" } ?? "nil"
    }

    static func seconds(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    /// Checks `fileExists` first on purpose: `resourceValues(forKeys:)`
    /// can return a stale cached size for a just-deleted path (reproduced
    /// on Darwin 27.3), and the ".part" legs label immediately after their
    /// deletes.
    static func existenceLabel(_ url: URL) -> String {
        guard FileManager.default.fileExists(atPath: url.path) else { return "ABSENT" }
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            return "exists(\(size)B)"
        }
        return "exists"
    }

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

    /// Resolves symlinks (TMPDIR sits under the /var symlink; libtorrent
    /// may echo either path form) and strips the trailing separator, so
    /// save-path comparisons don't depend on libtorrent's path echoing.
    static func normalizedSavePath(_ url: URL) -> String {
        var path = url.resolvingSymlinksInPath().standardizedFileURL.path
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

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

    /// Pumps the main run loop instead of parking the thread, so
    /// @MainActor work (engine event delivery) keeps running. That is why
    /// scenarios here must not use `DispatchSemaphore.wait()`: a semaphore
    /// blocks main-actor delivery, so the scenario could never observe the
    /// event and would fail for the wrong reason.
    static func waitForMainActorFlag(_ flag: SyncFlag, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !flag.value {
            if Date() >= deadline {
                return false
            }
            // The trailing sleep bounds the spin in case the run loop has no
            // sources and returns at once.
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            Thread.sleep(forTimeInterval: 0.002)
        }
        return true
    }

    /// Records outcomes across closures without capturing mutable locals.
    /// Lock-guarded: `alerts` polls it from the main thread while the
    /// driving Task writes from the cooperative pool, where the semaphore
    /// scenarios' happens-before edge does not exist.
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

    /// Flushes because the process exits right after; a pipe would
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