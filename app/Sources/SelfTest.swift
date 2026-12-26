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
        "scriptingeA": scriptingeAScenario,
        "savepath": savepathScenario,
        "library": libraryScenario,
    ]

    // New scenarios do NOT go in this file. Put each new scenario in the
    // functional sub-file matching what it tests — SelfTestEngine /
    // SelfTestStorage / SelfTestPeers / SelfTestAppLayer / SelfTestScripting —
    // as an `extension SelfTest`, and register its name in the registry table
    // above. This file holds the harness only: entry point, registry, and
    // shared helpers.

    // MARK: - Piece 2i scenario helpers

    /// Result of one queue-move verification.
    struct QueueCheck {
        let passed: Bool
        let detail: String
    }

    /// Reads a torrent's status until `predicate` holds, or the bound expires.
    ///
    /// Returns the LAST observed snapshot when the predicate never held, so a
    /// FAIL line can show what was actually seen rather than just "no". The
    /// bound matters: a mutator that never lands must fail here, not pass.
    static func pollStatus(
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

    static func pollStatusPair(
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
    static func applyAndVerify(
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

    static func queueCheck(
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
    static func pollGlobalLimit(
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
    static func pollTorrentLimit(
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
    static func text(_ value: Int?) -> String {
        value.map(String.init) ?? "nil"
    }

    /// Renders an optional Bool for a PASS line. Deliberately does NOT use
    /// `String.init(Bool)` / `.map(String.init)`: that overload resolution
    /// times out the type-checker when written inside an interpolation
    /// (observed in piece 3c's first build).
    static func boolText(_ value: Bool?) -> String {
        value.map { $0 ? "true" : "false" } ?? "nil"
    }

    static func seconds(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    /// File-existence evidence for one path: "exists(<size>B)" or "ABSENT".
    /// Used by the `deletefiles` PASS lines (piece 3d), which must print what
    /// is actually on disk, not just an "ok".
    static func existenceLabel(_ url: URL) -> String {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            return "exists(\(size)B)"
        }
        return FileManager.default.fileExists(atPath: url.path) ? "exists" : "ABSENT"
    }

    /// One-line listing of a directory (files with sizes, subdirectories
    /// one level deep) — printed evidence for the `deletefiles` checks
    /// (piece 3d), so the on-disk shape is visible in the output rather
    /// than assumed.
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

    /// Joins two elapsed times for a PASS line. Concatenating two formatted
    /// numbers directly renders "0.00.0", which reads as a typo.
    static func joinedWait(_ a: String, _ b: String) -> String {
        a + "+" + b
    }

    /// Prints a state by name so a PASS line shows the transition rather than
    /// just "ok". Exhaustive over the frozen `TorrentState` plus a `default:`
    /// for version drift.
    static func stateName(_ state: TorrentState) -> String {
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
    /// `session`/`addremove`/`status` scenarios read it after a semaphore's
    /// happens-before edge; piece 2f's `alerts` scenario polls it from the main
    /// thread while the driving Task writes it from the cooperative pool, where
    /// there is no such edge.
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

    /// Human-readable rendering of capability flags for PASS-line details —
    /// the asserted values, not just "ok" (step 2 pass/fail discipline).
    static func capabilityDetail(_ caps: EngineCapabilities) -> String {
        "dht=\(caps.contains(.dht)) "
            + "peerEncryptionMSEPE=\(caps.contains(.peerEncryptionMSEPE)) "
            + "httpsTrackers=\(caps.contains(.httpsTrackers))"
    }

    // MARK: - Reporting

    /// Prints one "SELFTEST[<scenario>]: PASS|FAIL <check> <detail>" line and
    /// flushes stdout (the process exits immediately afterwards; explicit flush
    /// removes any doubt about buffered output when stdout is a pipe).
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