import XCTest
@testable import LittleTorrent

// Sleep-prevention test surface: SleepPreventionMode (menu labels, raw
// values, per-state predicate, store round-trip), SleepAssertionKeeper
// (the transition table, against a recording fake runner), and
// SleepPreventionController (wiring over a real TorrentListViewModel +
// FakeEngine). Every UserDefaults touch is an ephemeral suite, never
// .standard; no test drives the real runner through the bootstrap.
//
// The real-runner probe proves only that the SDK accepts the option
// combination and that tokens pair repeatably — not that system sleep is
// actually prevented (unobservable headlessly).

// MARK: - Recording fake runner

/// Records every begin (with its reason) and every ended token; each
/// begin returns a DISTINCT token so "end releases the held token" is
/// testable by identity.
private final class RecordingAssertionRunner: SleepAssertionRunning {
    private(set) var beganReasons: [String] = []
    private(set) var endedTokens: [SleepAssertionToken] = []

    func begin(reason: String) -> SleepAssertionToken {
        beganReasons.append(reason)
        return SleepAssertionToken()
    }

    func end(_ token: SleepAssertionToken) {
        endedTokens.append(token)
    }
}

// MARK: - Tests

final class SleepPreventionTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.littorrent.tests.sleep-prevention-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        XCTAssertNotNil(defaults,
                        "ephemeral suite \(suiteName ?? "<nil>") could not be created")
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults?.removePersistentDomain(forName: suiteName)
        Thread.sleep(forTimeInterval: 0.15)
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suiteName ?? "<nil>").plist")
        try? FileManager.default.removeItem(at: plist)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private let savePath = URL(fileURLWithPath: "/tmp/lt-xctest-sleep-prevention")

    // MARK: 1. The mode enum

    func testMenuLabelsAreTheUsersVerbatimSet() {
        // The settings combo renders menuLabel for every entry, so these
        // pins are what the dropdown says.
        XCTAssertEqual(SleepPreventionMode.never.menuLabel, "Don't prevent sleep")
        XCTAssertEqual(
            SleepPreventionMode.downloading.menuLabel,
            "Downloading: Prevent sleep while at least one torrent is in "
                + "the downloading state")
        XCTAssertEqual(SleepPreventionMode.downloadingOrSeeding.menuLabel,
                       "Downloading or Seeding")
        // A fourth mode would silently join the combo's ForEach.
        XCTAssertEqual(SleepPreventionMode.allCases,
                       [.never, .downloading, .downloadingOrSeeding])
    }

    func testRawValuesAreStableStrings() {
        // The persisted form: stable strings — renaming one orphans the
        // stored value (it degrades to the default on the next load).
        XCTAssertEqual(SleepPreventionMode.never.rawValue, "never")
        XCTAssertEqual(SleepPreventionMode.downloading.rawValue, "downloading")
        XCTAssertEqual(SleepPreventionMode.downloadingOrSeeding.rawValue,
                       "downloadingOrSeeding")
        for mode in SleepPreventionMode.allCases {
            XCTAssertEqual(SleepPreventionMode(rawValue: mode.rawValue), mode,
                           "rawValue round-trip failed for \(mode)")
        }
        XCTAssertNil(SleepPreventionMode(rawValue: "not-a-mode"),
                     "an unknown raw value must not decode")
    }

    // MARK: The state-mapping predicate (every TorrentState case + nil)

    func testPredicateNeverModeIsAlwaysFalse() {
        for state in [TorrentState.paused, .stopped, .checking,
                      .checkingResumeData, .fetchingMetadata, .queued,
                      .downloading, .seeding, .allocating, .moving]
            as [TorrentState?] + [nil] {
            XCTAssertFalse(SleepPreventionMode.never.preventsSleep(for: state),
                           ".never must hold no assertion for \(String(describing: state))")
        }
    }

    func testPredicateDownloadingModeMapping() {
        // isActive minus seeding: the downloading state plus transitional
        // states that are active work toward download completion.
        let expected: [(TorrentState?, Bool)] = [
            (.downloading, true),
            (.checking, true),
            (.checkingResumeData, true),
            (.fetchingMetadata, true),
            (.allocating, true),
            (.moving, true),
            (.seeding, false),   // the user's option list separates it
            (.paused, false),    // no work — sleep interrupts nothing
            (.queued, false),    // waiting for a slot — no work
            (.stopped, false),   // out of the engine's view — no work
            (nil, false),        // no fact yet — nil is not a guess
        ]
        for (state, expectedValue) in expected {
            XCTAssertEqual(
                SleepPreventionMode.downloading.preventsSleep(for: state),
                expectedValue,
                ".downloading mapping drifted for \(String(describing: state))")
        }
    }

    func testPredicateDownloadingOrSeedingModeMapping() {
        // The mapping is exactly TorrentState.isActive.
        let expected: [(TorrentState?, Bool)] = [
            (.downloading, true),
            (.checking, true),
            (.checkingResumeData, true),
            (.fetchingMetadata, true),
            (.allocating, true),
            (.moving, true),
            (.seeding, true),    // THE difference from .downloading mode
            (.paused, false),
            (.queued, false),
            (.stopped, false),   // not isActive (2026-12-27 pause/stop fix)
            (nil, false),
        ]
        for (state, expectedValue) in expected {
            XCTAssertEqual(
                SleepPreventionMode.downloadingOrSeeding.preventsSleep(for: state),
                expectedValue,
                ".downloadingOrSeeding mapping drifted for \(String(describing: state))")
        }
        // Positive control: the mode's answer must equal isActive.
        for state in [TorrentState.paused, .stopped, .checking,
                      .checkingResumeData, .fetchingMetadata, .queued,
                      .downloading, .seeding, .allocating, .moving] {
            XCTAssertEqual(
                SleepPreventionMode.downloadingOrSeeding.preventsSleep(for: state),
                state.isActive,
                ".downloadingOrSeeding must equal TorrentState.isActive")
        }
    }

    // MARK: The pure global condition

    func testConditionHoldsAggregatesGloballyOverRows() {
        // ANY row in the FULL library matching the mode holds the
        // condition — order-independent, nil states inert.
        let downloading = TorrentRow(id: "a", name: "a", progress: 0.5,
                                     state: .downloading)
        let seeding = TorrentRow(id: "b", name: "b", progress: 1.0,
                                 state: .seeding)
        let paused = TorrentRow(id: "c", name: "c", progress: 0.0,
                                state: .paused)
        let stateless = TorrentRow(id: "d", name: "d", progress: 0.0,
                                   state: nil)

        XCTAssertFalse(SleepPreventionCondition.holds(
            rows: [], mode: .downloading), "an empty library holds nothing")
        XCTAssertFalse(SleepPreventionCondition.holds(
            rows: [paused, stateless, seeding], mode: .downloading),
            "seeding/paused/nil rows must not hold .downloading mode")
        XCTAssertTrue(SleepPreventionCondition.holds(
            rows: [paused, stateless, downloading], mode: .downloading),
            "ONE downloading row anywhere in the library holds the condition")
        XCTAssertTrue(SleepPreventionCondition.holds(
            rows: [paused, stateless, seeding], mode: .downloadingOrSeeding),
            "seeding holds .downloadingOrSeeding mode")
        XCTAssertFalse(SleepPreventionCondition.holds(
            rows: [paused, stateless], mode: .downloadingOrSeeding),
            "paused/nil-only rows hold nothing under either mode")
        XCTAssertFalse(SleepPreventionCondition.holds(
            rows: [downloading], mode: .never), ".never holds nothing, ever")
    }

    // MARK: Store round-trip + degrade + ownership (the SSOT discipline)

    func testSleepModeStoreRoundTripsEveryMode() {
        let store = PreferencesStore(defaults: defaults)
        // Default: .never — opt-in.
        XCTAssertEqual(store.load().sleepPreventionMode, .never)
        for mode in SleepPreventionMode.allCases {
            store.save(AppPreferences(sleepPreventionMode: mode))
            XCTAssertEqual(store.load().sleepPreventionMode, mode,
                           "mode \(mode) did not round-trip through the suite")
        }
    }

    @MainActor
    func testSleepModeChangeNeverClobbersOtherHolders() {
        // A write through any holder must preserve the other holders'
        // fields (same shape as PreferencesCompositionTests' clobber pin).
        let store = PreferencesStore(defaults: defaults)
        let loaded = store.load()
        let model = PreferencesModel(preferences: loaded, store: store)
        let vm = TorrentListViewModel(
            engine: FakeEngine(),
            savePathProvider: { self.savePath },
            preferences: loaded,
            preferencesStore: store)

        model.update(sleepPreventionMode: .downloadingOrSeeding)
        XCTAssertEqual(store.load().sleepPreventionMode, .downloadingOrSeeding,
                       "the window's update must persist the sleep mode")

        vm.setNameFilter("mine")
        vm.setStatusFilter(.seeding)
        let afterToolbar = store.load()
        XCTAssertEqual(afterToolbar.sleepPreventionMode, .downloadingOrSeeding,
                       "the toolbar's write-through must NOT clobber the window's sleep-mode change")
        XCTAssertEqual(afterToolbar.nameFilter, "mine")

        let folder = URL(fileURLWithPath: "/tmp/ssot-sleep-folder")
        model.update(saveLocation: .folder(folder))
        let afterWindow = store.load()
        XCTAssertEqual(afterWindow.sleepPreventionMode, .downloadingOrSeeding,
                       "the window's saveLocation update must NOT clobber its own sleep-mode field")
        XCTAssertEqual(afterWindow.saveLocation, .folder(folder))
        XCTAssertEqual(afterWindow.nameFilter, "mine",
                       "the window's update must NOT clobber the toolbar's filter change")
        // The model's published copy converged from the store — the
        // watcher must never serve a stale mode.
        XCTAssertEqual(model.preferences.sleepPreventionMode, .downloadingOrSeeding)
        XCTAssertEqual(model.preferences.saveLocation, .folder(folder))
    }

    // MARK: 2. The keeper transition table (recording fake — no system state)

    func testKeeperFalseToFalseIsANoOp() {
        let runner = RecordingAssertionRunner()
        let keeper = SleepAssertionKeeper(runner: runner)
        keeper.update(condition: false, reason: "r")
        keeper.update(condition: false, reason: "r")
        XCTAssertFalse(keeper.isHolding)
        XCTAssertEqual(runner.beganReasons, [])
        XCTAssertTrue(runner.endedTokens.isEmpty)
    }

    func testKeeperFalseToTrueBeginsExactlyOnce() {
        let runner = RecordingAssertionRunner()
        let keeper = SleepAssertionKeeper(runner: runner)
        keeper.update(condition: true, reason: "downloading")
        XCTAssertTrue(keeper.isHolding, "false→true must begin the assertion")
        XCTAssertEqual(runner.beganReasons, ["downloading"],
                       "exactly one begin, with the passed reason")
        XCTAssertTrue(runner.endedTokens.isEmpty)
    }

    func testKeeperTrueToTrueDoesNotStack() {
        // The polling watcher evaluates every tick; true→true must keep
        // the ONE held assertion — a stacking mutation leaks one per tick.
        let runner = RecordingAssertionRunner()
        let keeper = SleepAssertionKeeper(runner: runner)
        for _ in 0..<5 {
            keeper.update(condition: true, reason: "downloading")
        }
        XCTAssertTrue(keeper.isHolding)
        XCTAssertEqual(runner.beganReasons.count, 1,
                       "true→true must NOT stack — one assertion for the whole period")
        XCTAssertTrue(runner.endedTokens.isEmpty)
    }

    func testKeeperTrueToFalseEndsTheHeldToken() {
        let runner = RecordingAssertionRunner()
        let keeper = SleepAssertionKeeper(runner: runner)
        keeper.update(condition: true, reason: "downloading")
        keeper.update(condition: false, reason: "downloading")
        XCTAssertFalse(keeper.isHolding, "true→false must release")
        XCTAssertEqual(runner.beganReasons.count, 1)
        XCTAssertEqual(runner.endedTokens.count, 1,
                       "true→false must end exactly the held assertion")
        keeper.update(condition: false, reason: "downloading")
        XCTAssertEqual(runner.endedTokens.count, 1)
    }

    func testKeeperReleaseEndsHeldAssertionAndIsIdempotent() {
        // release ends whatever is held; a second release is a no-op —
        // detach may run after a true→false already ended it.
        let runner = RecordingAssertionRunner()
        let keeper = SleepAssertionKeeper(runner: runner)
        keeper.release() // nothing held — no-op
        XCTAssertTrue(runner.endedTokens.isEmpty)
        keeper.update(condition: true, reason: "downloading")
        keeper.release()
        XCTAssertFalse(keeper.isHolding)
        XCTAssertEqual(runner.endedTokens.count, 1)
        keeper.release() // idempotent
        XCTAssertEqual(runner.endedTokens.count, 1)
        // A begin after a release works again — the machine is reusable.
        keeper.update(condition: true, reason: "downloading")
        XCTAssertTrue(keeper.isHolding)
        XCTAssertEqual(runner.beganReasons.count, 2)
    }

    // MARK: 3. The controller wiring (real view model, FakeEngine)

    /// Builds a controller over a real `TorrentListViewModel` (FakeEngine)
    /// and a PreferencesModel over the ephemeral suite.
    @MainActor
    private func makeWiredController(
        runner: RecordingAssertionRunner,
        mode: SleepPreventionMode
    ) throws -> (controller: SleepPreventionController,
                viewModel: TorrentListViewModel,
                preferences: PreferencesModel,
                engine: FakeEngine) {
        let store = PreferencesStore(defaults: defaults)
        let preferences = PreferencesModel(
            preferences: store.load(), store: store)
        preferences.update(sleepPreventionMode: mode)
        let engine = FakeEngine()
        let viewModel = TorrentListViewModel(
            engine: engine,
            savePathProvider: { self.savePath },
            preferences: store.load(),
            preferencesStore: store)
        let controller = SleepPreventionController(
            viewModel: viewModel,
            preferencesModel: preferences,
            keeper: SleepAssertionKeeper(runner: runner))
        return (controller, viewModel, preferences, engine)
    }

    @MainActor
    func testControllerWiringTracksTheLibraryGlobally() async throws {
        let runner = RecordingAssertionRunner()
        let wired = try makeWiredController(runner: runner, mode: .downloading)
        let controller = wired.controller
        let vm = wired.viewModel

        let id = try await vm.add(torrentData: Data("fake-torrent".utf8))
        let torrent = await wired.engine.torrent(id: id) as? FakeTorrent
        XCTAssertNotNil(torrent, "the fake engine must have the added torrent")
        torrent?.setStatus(makeFakeStatus(name: "downloader", state: .downloading))
        await vm.refreshStatuses()
        XCTAssertEqual(vm.rows.first?.state, .downloading)
        controller.refresh()
        XCTAssertEqual(runner.beganReasons,
                       [SleepPreventionController.reasonText(for: .downloading)])

        // A hiding filter empties visibleRows — the assertion must NOT end
        // (the download is still running); the seam reads rows, not
        // visibleRows.
        vm.setNameFilter("no-such-name-matches-this")
        XCTAssertTrue(vm.visibleRows.isEmpty,
                      "pre-condition sanity: the filter hides every row")
        controller.refresh()
        XCTAssertEqual(runner.beganReasons.count, 1,
                       "a hiding filter must NOT end the assertion — the seam reads rows, not visibleRows")
        XCTAssertEqual(runner.endedTokens.count, 0)

        vm.setNameFilter("")
        torrent?.setStatus(makeFakeStatus(name: "downloader", state: .seeding))
        await vm.refreshStatuses()
        controller.refresh()
        XCTAssertEqual(runner.endedTokens.count, 1,
                       "true→false through the wiring must end the assertion")

        // Switching the mode makes seeding match — the next evaluation
        // begins again (the mode is re-read live).
        wired.preferences.update(sleepPreventionMode: .downloadingOrSeeding)
        controller.refresh()
        XCTAssertEqual(runner.beganReasons.count, 2,
                       "a mode change must take effect on the next evaluation")
        XCTAssertEqual(runner.endedTokens.count, 1)
    }

    @MainActor
    func testControllerStartEvaluatesSynchronouslyAndDetachStopsResurrection() async throws {
        // start()'s first evaluation is synchronous — a relaunch with
        // matching torrents holds immediately, no timer gap.
        let runner = RecordingAssertionRunner()
        let wired = try makeWiredController(
            runner: runner, mode: .downloadingOrSeeding)
        let controller = wired.controller
        let id = try await wired.viewModel.add(torrentData: Data("fake-torrent".utf8))
        let torrent = await wired.engine.torrent(id: id) as? FakeTorrent
        torrent?.setStatus(makeFakeStatus(name: "seeder", state: .seeding))
        await wired.viewModel.refreshStatuses()

        controller.start()
        // NO await between start() and the assertion: the first evaluation
        // is synchronous on the main actor.
        XCTAssertEqual(runner.beganReasons.count, 1,
                       "start() must evaluate synchronously — a seeding torrent holds .downloadingOrSeeding immediately")

        // detach() is the quit path: a late in-flight evaluation must NOT
        // resurrect the assertion (the isDetached guard).
        controller.detach()
        XCTAssertEqual(runner.endedTokens.count, 1,
                       "detach must release the held assertion")
        controller.refresh() // would re-begin without the guard
        XCTAssertEqual(runner.beganReasons.count, 1,
                       "an evaluation after detach must not resurrect the assertion")
        controller.detach() // idempotent
        XCTAssertEqual(runner.endedTokens.count, 1)
    }

    // MARK: - Idle-CPU gating
    //
    // The 5 s timer runs only while the setting is one of the two enabling
    // values — or while an assertion is held and needs releasing. .never
    // runs no timer; a mode change wakes the gate immediately via the
    // preferences subscription. Only the gate's decision (isPolling) is
    // asserted, never timer timing.

    @MainActor
    func testSleepPollIntervalIs5Seconds() {
        XCTAssertEqual(SleepPreventionController.pollInterval, 5.0,
                       "the sleep-prevention poll must run at 5 s — the "
                       + "requirement's new cadence (was 1 s)")
    }

    @MainActor
    func testPollGateTruthTableOverSettings() async throws {
        let neverWired = try makeWiredController(
            runner: RecordingAssertionRunner(), mode: .never)
        neverWired.controller.start()
        XCTAssertFalse(neverWired.controller.isPolling,
                       ".never runs NO poll timer — the setting gate")
        neverWired.controller.detach()

        // The enabling values arm the timer even with an empty library:
        // the poll IS the detection mechanism for the transition INTO the
        // enabled states.
        for mode in [SleepPreventionMode.downloading,
                     .downloadingOrSeeding] {
            let wired = try makeWiredController(
                runner: RecordingAssertionRunner(), mode: mode)
            wired.controller.start()
            XCTAssertTrue(wired.controller.isPolling,
                          "\(mode) must poll — the detection mechanism")
            wired.controller.detach()
        }
    }

    @MainActor
    func testModeChangeFromNeverWakesThePollGate() async throws {
        // Without the wake subscription a flip to .downloading could never
        // re-arm — the gate would starve. The subscription makes the flip
        // effective immediately.
        let wired = try makeWiredController(
            runner: RecordingAssertionRunner(), mode: .never)
        wired.controller.start()
        XCTAssertFalse(wired.controller.isPolling,
                       "precondition: .never armed no timer")
        wired.preferences.update(sleepPreventionMode: .downloading)
        let deadline = Date().addingTimeInterval(2)
        while !wired.controller.isPolling, Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(wired.controller.isPolling,
                      "a Settings-window mode change must wake the gate "
                      + "immediately (the preferences subscription), not wait "
                      + "for a timer the .never gate cancelled")
        wired.controller.detach()
    }

    @MainActor
    func testNeverModeWithHeldAssertionReleasesThenStopsPolling() async throws {
        // An assertion held under .downloading keeps the poll armed even
        // after the setting flips to .never, until the next evaluation
        // releases it.
        let runner = RecordingAssertionRunner()
        let wired = try makeWiredController(runner: runner, mode: .downloading)
        let id = try await wired.viewModel.add(
            torrentData: Data("fake-torrent".utf8))
        let torrent = await wired.engine.torrent(id: id) as? FakeTorrent
        torrent?.setStatus(makeFakeStatus(name: "downloader", state: .downloading))
        await wired.viewModel.refreshStatuses()
        wired.controller.start()
        XCTAssertEqual(runner.beganReasons.count, 1,
                       "precondition: the downloading torrent holds")
        XCTAssertTrue(wired.controller.isPolling,
                      "precondition: .downloading polls")

        wired.preferences.update(sleepPreventionMode: .never)
        let deadline = Date().addingTimeInterval(2)
        while runner.endedTokens.isEmpty || wired.controller.isPolling,
              Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(runner.endedTokens.count, 1,
                       "the held assertion must be released once the setting is .never")
        XCTAssertFalse(wired.controller.isPolling,
                       "with nothing held and .never set, the gate cancels the timer")
        wired.controller.detach()
    }

    @MainActor
    func testReasonTextCoversEveryMode() {
        for mode in SleepPreventionMode.allCases {
            let reason = SleepPreventionController.reasonText(for: mode)
            XCTAssertTrue(reason.contains("LittleTorrent"),
                          "the reason for \(mode) must name the app: \(reason)")
        }
        // The reason is the debugging record of why the assertion was
        // begun, so the two active modes' reasons must be distinct.
        XCTAssertNotEqual(
            SleepPreventionController.reasonText(for: .downloading),
            SleepPreventionController.reasonText(for: .downloadingOrSeeding))
    }

    // MARK: The light real-runner probe (what it proves / cannot prove — see the file header)

    func testSystemRunnerBeginsAndEndsARealActivity() {
        // What the probe proves and cannot — see the file header.
        let runner = SystemSleepAssertionRunner()
        let token = runner.begin(reason: "LittleTorrent XCTest probe — sleep prevention")
        XCTAssertNotNil(token.native, "beginActivity must return a token object")
        XCTAssertTrue(token.native is NSObject,
                      "positive control: the token is an NSObject (the SDK's id <NSObject> import)")
        runner.end(token) // must not crash; the assertion is released

        let token2 = runner.begin(reason: "LittleTorrent XCTest probe — second pair")
        XCTAssertFalse(token2 === token, "each begin returns a distinct token")
        runner.end(token2)
    }
}