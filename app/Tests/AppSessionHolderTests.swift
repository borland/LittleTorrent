import AppKit
import XCTest
@testable import LittleTorrent

// The process-wide app session: `AppSessionHolder` owns the composition
// root's bootstrapped state OUTSIDE any window, and `startBootstrapIfNeeded`
// must be idempotent — the first caller runs the bootstrap (starting the
// session EXACTLY ONCE), every later caller (a dock-icon reopen after the
// last window closed) joins the same task and observes the SAME published
// state.
//
// Driven against FakeEngine over an injected environment factory — no
// libtorrent, no bridge, no window. The window-lifecycle behavior itself
// is verified interactively; what's pinned here is the logic that makes
// it work: single bootstrap, same-model reopen, text-not-crash failure,
// retryability after failure, and a once-only scripting handoff.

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
        // A failure must stay retryable by a later window — the
        // reset-on-failure in bootstrap()'s catch keeps that behavior.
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

        await holder.startBootstrapIfNeeded()
        let retried = await MainActor.run { (viewModel: holder.viewModel, startupError: holder.startupError) }
        XCTAssertNotNil(retried.viewModel, "a retry after failure must publish the view model")
        XCTAssertEqual(engine.startCount, 1, "the retry starts the session exactly once")
    }

    // MARK: Scripting handoff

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

    // MARK: Queue limits construction flow

    func testBootstrapFlowsPersistedQueueLimitsIntoSessionStart() async throws {
        // The bootstrap must load the PERSISTED queue limits BEFORE
        // startSession and pass them into the session settings — starting
        // without them cannot pass.
        //
        // The values go into the holder's EPHEMERAL suite (F12 discipline
        // — never `.standard`). Tests run serially in this target; the
        // defer restores the suite to its pre-test shape.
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

    /// Distinctive persisted limits (6 downloads, UNLIMITED seeds — the
    /// -1 sentinel; a flow that dropped, swapped, or numericized them
    /// fails the test).
    ///
    /// SYNCHRONOUS @MainActor on purpose: `PreferencesHolder.testSuiteName`
    /// is main-actor isolated, and the cleanup's `Thread.sleep` is flagged
    /// by the Swift 6 checker in async contexts — this target tolerates
    /// zero new warnings, so the suite touches live in synchronous helpers.
    @MainActor
    private func seedEphemeralSuiteQueueLimits() {
        let suite = UserDefaults(suiteName: PreferencesHolder.testSuiteName)
        XCTAssertNotNil(suite,
                        "the holder's ephemeral suite could not be created")
        suite?.set(6, forKey: "queueMaxActiveDownloads")
        suite?.set(-1, forKey: "queueMaxActiveSeeds")
    }

    /// Restores the suite to its pre-test shape. Synchronous for the same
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

    // MARK: Quit path

    func testPersistForTerminationWritesTheLibraryAndSavesSessionState() async throws {
        // The library write is asserted through a SECOND store instance
        // over the same resume dir — cross-instance durability, not just
        // an in-memory read-back.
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
        // Nothing bootstrapped: the hook is an immediate, crash-free no-op.
        struct Boom: Error {}
        let holder = await AppSessionHolder(
            environmentFactory: { throw Boom() },
            scriptingInstaller: { _ in })

        await holder.persistForTermination()

        XCTAssertEqual(TorrentLibraryStore(directory: tempResumeDir).load().count, 0,
                       "a no-bootstrapped quit writes nothing")
    }

    func testApplicationShouldTerminateIsTerminateNowOnAnyTestPath() async {
        // This process IS a test path (hosted XCTest run), so the delegate
        // must return .terminateNow without touching the holder — a test
        // run must never write the user's REAL resume directory.
        // Regression pin: under an LT_SELFTEST-only guard this would return
        // .terminateLater whenever the hosted app's bootstrap published a
        // view model.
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
