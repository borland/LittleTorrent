import AppKit
import XCTest
@testable import LittleTorrent

// Improvement 1 XCTest surface: the process-wide app session — the blank-
// window fix's pure-logic core. `AppSessionHolder` owns the composition
// root's bootstrapped state OUTSIDE any window, and `startBootstrapIfNeeded`
// must be idempotent: the first caller runs the bootstrap (starting the
// session EXACTLY ONCE), every later caller (a dock-icon reopen after the
// last window closed) joins the same task and observes the SAME published
// state.
//
// These tests drive the holder against FakeEngine over an injected
// environment factory (AppEnvironment's `engine:` injection point) — no
// libtorrent, no bridge, no window. The window-lifecycle behavior itself
// (close → app alive → reopen → state intact) is verified interactively
// (osascript); what is pinned HERE is the logic that makes it work:
//
//  - testBootstrapStartsTheSessionExactlyOnceAcrossCalls — the idempotency
//    (the pre-fix bug: every new window bootstrapped a FRESH session).
//  - testReopenedWindowObservesTheSameModelWithItsRows — the reopen shows
//    the EXISTING state: the same view model instance, rows intact.
//  - testBootstrapFailurePublishesErrorAndKeepsViewModelNil — the failure
//    path is text, never a crash, and shows no list.
//  - testFailedBootstrapIsRetryableByALaterWindow — the pre-fix
//    per-window-retry semantics survive the move to the singleton.
//  - testScriptingInstallerReceivesTheBootstrappedModelExactlyOnce — the
//    piece 4c handoff happens once, with the live model.

final class AppSessionHolderTests: XCTestCase {

    private var tempResumeDir: URL!

    override func setUpWithError() throws {
        tempResumeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-appsession-\(UUID().uuidString)",
                                   isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempResumeDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempResumeDir)
    }

    /// An environment factory over the given engine and the test's temp
    /// resume directory — never the real Application Support location.
    private func factory(engine: FakeEngine) -> @MainActor () throws -> AppEnvironment {
        { try AppEnvironment(resumeDirectory: self.tempResumeDir, engine: engine) }
    }

    // MARK: Idempotency

    func testBootstrapStartsTheSessionExactlyOnceAcrossCalls() async throws {
        let engine = FakeEngine()
        let holder = await AppSessionHolder(
            environmentFactory: factory(engine: engine),
            scriptingInstaller: { _ in })

        await holder.startBootstrapIfNeeded()
        await holder.startBootstrapIfNeeded()
        await holder.startBootstrapIfNeeded()

        let state = await MainActor.run { (viewModel: holder.viewModel, startupError: holder.startupError) }
        XCTAssertEqual(engine.startCount, 1,
                       "bootstrap must start the session AT MOST ONCE — the "
                       + "pre-fix bug re-bootstrapped a fresh session per window")
        XCTAssertNil(state.startupError)
        XCTAssertNotNil(state.viewModel, "a successful bootstrap publishes the view model")
    }

    func testReopenedWindowObservesTheSameModelWithItsRows() async throws {
        // The blank-window scenario, at the logic layer: a "window"
        // bootstraps and adds a torrent; closing the window and reopening
        // (a later startBootstrapIfNeeded call) must observe the SAME view
        // model instance with its rows intact — never a fresh, blank one.
        let engine = FakeEngine()
        let holder = await AppSessionHolder(
            environmentFactory: factory(engine: engine),
            scriptingInstaller: { _ in })

        await holder.startBootstrapIfNeeded()
        let firstModel = await MainActor.run { holder.viewModel }
        let first = try XCTUnwrap(firstModel, "first bootstrap must publish a view model")

        _ = try await first.add(torrentData: Data("not-a-real-torrent-but-fake-accepts".utf8))
        let rowsBefore = await MainActor.run { first.rows.count }
        XCTAssertEqual(rowsBefore, 1)

        // "Reopen": joins the completed bootstrap instead of re-running it.
        await holder.startBootstrapIfNeeded()
        let secondModel = await MainActor.run { holder.viewModel }
        let second = try XCTUnwrap(secondModel, "the reopened window must still see a view model")

        XCTAssertTrue(first === second,
                      "reopen must observe the SAME view model — a fresh one is the blank window")
        let rowsAfter = await MainActor.run { second.rows.count }
        XCTAssertEqual(rowsAfter, 1, "the existing torrent state must survive the reopen")
        XCTAssertEqual(engine.startCount, 1, "reopen must not start a second session")
    }

    // MARK: Failure path

    func testBootstrapFailurePublishesErrorAndKeepsViewModelNil() async throws {
        struct Boom: Error {}
        let holder = await AppSessionHolder(
            environmentFactory: { throw Boom() },
            scriptingInstaller: { _ in })

        await holder.startBootstrapIfNeeded()

        let state = await MainActor.run { (viewModel: holder.viewModel, startupError: holder.startupError) }
        XCTAssertNil(state.viewModel, "a failed bootstrap publishes no view model")
        let error = try XCTUnwrap(state.startupError,
                                  "a failed bootstrap must publish the error as text (never a crash)")
        XCTAssertTrue(error.contains("Could not start the torrent session"),
                      "unexpected error text: \(error)")
    }

    func testFailedBootstrapIsRetryableByALaterWindow() async throws {
        // The pre-fix semantics the singleton must preserve: every NEW
        // window ran its own bootstrap, so a failure was retryable by the
        // next window. The reset-on-failure in bootstrap()'s catch keeps
        // that behavior.
        let engine = FakeEngine()
        var attempts = 0
        let holder = await AppSessionHolder(
            environmentFactory: {
                attempts += 1
                if attempts == 1 { throw FakeEngineError.addRejected }
                return try AppEnvironment(resumeDirectory: self.tempResumeDir, engine: engine)
            },
            scriptingInstaller: { _ in })

        await holder.startBootstrapIfNeeded()
        let failed = await MainActor.run { (viewModel: holder.viewModel, startupError: holder.startupError) }
        XCTAssertNil(failed.viewModel)
        XCTAssertNotNil(failed.startupError)

        // A later window retries and succeeds — with the SAME engine, so
        // the session start still happens exactly once overall.
        await holder.startBootstrapIfNeeded()
        let retried = await MainActor.run { (viewModel: holder.viewModel, startupError: holder.startupError) }
        XCTAssertNotNil(retried.viewModel, "a retry after failure must publish the view model")
        XCTAssertEqual(engine.startCount, 1, "the retry starts the session exactly once")
    }

    // MARK: Scripting handoff (piece 4c)

    func testScriptingInstallerReceivesTheBootstrappedModelExactlyOnce() async throws {
        let engine = FakeEngine()
        var installed: [TorrentListViewModel] = []
        let holder = await AppSessionHolder(
            environmentFactory: factory(engine: engine),
            scriptingInstaller: { model in installed.append(model) })

        await holder.startBootstrapIfNeeded()
        await holder.startBootstrapIfNeeded()

        let installedModel = await MainActor.run { holder.viewModel }
        let model = try XCTUnwrap(installedModel)
        XCTAssertEqual(installed.count, 1,
                       "the AE handler handoff must happen once, with the live model")
        XCTAssertTrue(installed.first === model)
    }

    // MARK: Queue limits construction flow (2026-12-27 enhancement)

    func testBootstrapFlowsPersistedQueueLimitsIntoSessionStart() async throws {
        // The construction-side apply path (2026-12-27 queue-management
        // enhancement): the bootstrap loads the PERSISTED queue limits
        // BEFORE startSession and passes them into the session settings —
        // a bootstrap that started the session without them (the pre-
        // enhancement order: startSession first, prefs loaded after)
        // cannot pass.
        //
        // The persisted values are written into the process-wide holder's
        // EPHEMERAL suite (PreferencesHolder.testSuiteName — the F12 test
        // discipline; never `.standard`). The guard test in
        // PreferencesCompositionTests establishes the same suite-write +
        // cleanup pattern; tests run serially in this target, and the
        // defer restores the suite to its pre-test shape (domain removal +
        // the on-disk plist, 5a's hygiene).
        await seedEphemeralSuiteQueueLimits()
        defer { await purgeEphemeralSuite() }

        let engine = FakeEngine()
        let holder = await AppSessionHolder(
            environmentFactory: factory(engine: engine),
            scriptingInstaller: { _ in })

        await holder.startBootstrapIfNeeded()

        let settings = engine.lastStartSettings
        XCTAssertEqual(settings?.maxActiveDownloads, 6,
                       "the persisted downloads limit must flow into the "
                       + "session settings at construction")
        XCTAssertNil(settings?.maxActiveSeeds,
                     "the persisted unlimited (-1 sentinel) seeds limit must "
                     + "arrive as unlimited (nil), never a number")
    }

    /// Writes the distinctive persisted queue limits (6 downloads,
    /// UNLIMITED seeds — the -1 sentinel; a flow that dropped the limits,
    /// swapped them, or turned "unlimited" into a number fails) into the
    /// holder's EPHEMERAL suite (PreferencesHolder.testSuiteName — the F12
    /// test discipline; never `.standard`).
    ///
    /// `@MainActor` + SYNCHRONOUS on purpose, matching the guard test in
    /// PreferencesCompositionTests: `PreferencesHolder.testSuiteName` is
    /// main-actor isolated, and the companion cleanup's `Thread.sleep` is
    /// flagged by the Swift 6 concurrency checker in async contexts — this
    /// target tolerates ZERO NEW warnings, so both suite touches live in
    /// synchronous helpers the async test reaches with `await`.
    @MainActor
    private func seedEphemeralSuiteQueueLimits() {
        let suite = UserDefaults(suiteName: PreferencesHolder.testSuiteName)
        XCTAssertNotNil(suite,
                        "the holder's ephemeral suite could not be created")
        suite?.set(6, forKey: "queueMaxActiveDownloads")
        suite?.set(-1, forKey: "queueMaxActiveSeeds")
    }

    /// Restores the ephemeral suite to its pre-test shape (domain removal +
    /// the on-disk plist, 5a's hygiene). Synchronous @MainActor for the same
    /// zero-new-warnings reason as the seed helper.
    @MainActor
    private func purgeEphemeralSuite() {
        UserDefaults(suiteName: PreferencesHolder.testSuiteName)?
            .removePersistentDomain(forName: PreferencesHolder.testSuiteName)
        Thread.sleep(forTimeInterval: 0.15)
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Preferences/\(PreferencesHolder.testSuiteName).plist")
        try? FileManager.default.removeItem(at: plist)
    }

    // MARK: Quit path (quit/restart persistence requirement)

    func testPersistForTerminationWritesTheLibraryAndSavesSessionState() async throws {
        // The quit-path payload: after bootstrap, the holder's termination
        // hook must (1) write the library — asserted through a SECOND store
        // instance over the SAME (temp) resume directory, the cross-instance
        // durability pattern — and (2) save the session state through the
        // retained environment's engine.
        let engine = FakeEngine()
        let holder = await AppSessionHolder(
            environmentFactory: factory(engine: engine),
            scriptingInstaller: { _ in })

        await holder.startBootstrapIfNeeded()
        let bootstrapped = await MainActor.run { holder.viewModel }
        let model = try XCTUnwrap(bootstrapped)
        _ = try await model.add(torrentData: Data("quit-path-bytes".utf8))

        await holder.persistForTermination()

        let reader = TorrentLibraryStore(directory: tempResumeDir)
        let loaded = reader.load()
        XCTAssertEqual(loaded.count, 1,
                       "the quit path must persist the library into the "
                       + "session's resume directory")
        XCTAssertEqual(loaded.first?.source, .torrentFile(Data("quit-path-bytes".utf8)))
        XCTAssertEqual(engine.saveSessionStateCount, 1,
                       "the quit path must save the session state exactly once")
    }

    func testPersistForTerminationWithNoBootstrappedSessionIsANoOp() async throws {
        // Bootstrap never ran (or failed): nothing to persist — the hook is
        // an immediate, crash-free no-op (the terminate path replies at
        // once; the pre-feature quit behavior).
        struct Boom: Error {}
        let holder = await AppSessionHolder(
            environmentFactory: { throw Boom() },
            scriptingInstaller: { _ in })

        await holder.persistForTermination()

        XCTAssertEqual(TorrentLibraryStore(directory: tempResumeDir).load().count, 0,
                       "a no-bootstrapped quit writes nothing")
    }

    func testApplicationShouldTerminateIsTerminateNowOnAnyTestPath() async {
        // The quit path's TEST-PATH guard (F12 — the quit-side counterpart
        // of the bootstrap's restore guard). This process IS a test path
        // (hosted XCTest run), so the delegate must return .terminateNow
        // without touching the holder or scheduling any persistence — a test
        // run must never write the user's REAL resume directory
        // (library.json / session-state.dat). Regression pin: under an
        // LT_SELFTEST-only guard (the pre-fix shape) this returns
        // .terminateLater whenever the hosted app's real bootstrap has
        // published a view model — the failure message names the guard.
        let reply = await MainActor.run {
            ScriptingAppDelegate().applicationShouldTerminate(NSApplication.shared)
        }
        XCTAssertEqual(
            reply, .terminateNow,
            "the termination path must be .terminateNow on ANY test path "
            + "(PreferencesHolder.isTestPath), not just LT_SELFTEST — a "
            + "hosted test run must never persist into the user's real "
            + "resume directory")
    }
}
