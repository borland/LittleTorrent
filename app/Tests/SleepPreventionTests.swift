import XCTest
@testable import LittleTorrent

// Sleep-prevention XCTest surface (enhancement, 2026-12-27: "Add a setting
// to prevent the computer from sleeping while <downloading>").
//
// The three layers, tested at the right seam (the house pattern: pure
// derivations + thin platform wrappers):
//  1. `SleepPreventionMode` — the three verbatim menu labels, the stable
//     raw values, the per-state predicate over EVERY `TorrentState` case
//     plus nil, and the store round-trip / per-field degrade / ownership
//     non-clobber (the SSOT discipline extended to the new field).
//  2. `SleepAssertionKeeper` — the transition table (false→true begins;
//     true→true NEVER stacks; true→false ends; release is idempotent)
//     against a RECORDING fake runner: no system power state is touched
//     by any keeper test.
//  3. `SleepPreventionController` — the wiring over a REAL
//     `TorrentListViewModel` (FakeEngine): the global-vs-visibleRows seam
//     (a filter that hides every downloading torrent must NOT release the
//     assertion), the synchronous first evaluation at start(), the
//     detach-after-quit no-resurrection guard, and the light real-NSProcessInfo
//     probe (documented below: what it proves and what it cannot).
//
// F12 discipline: every UserDefaults touch is an ephemeral
// `UserDefaults(suiteName:)` suite — never `.standard`. The controller
// tests build their PreferencesModel over such a suite; the production
// wiring is guarded off the test path in AppSessionHolder.bootstrap, so
// no test ever drives the REAL runner through the bootstrap.
//
// 🔴 The real-runner probe (testSystemRunnerBeginsAndEndsARealActivity)
// proves EXACTLY: the macOS 27 SDK accepts the `[.background,
// .idleSystemSleepDisabled]` option combination (no trap/exception),
// `beginActivity` returns a token object, and `endActivity` pairs with it
// (twice — repeatable). It does NOT prove that system sleep is actually
// prevented — that is unobservable headlessly (and TCC blocks UI
// automation); actual power-management behavior is user-eyeball. The
// probe's assertion lives in the TEST process for microseconds and is
// ended before the test returns.

// MARK: - Recording fake runner

/// The keeper's injected seam: records every begin (with its reason) and
/// every ended token. Each begin returns a DISTINCT token instance, so
/// "end releases the HELD token" is testable by identity.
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
        // The requirement's three option strings, VERBATIM — the settings
        // combo renders `menuLabel` for every entry, so pinning the strings
        // here pins what the dropdown says (any rewording fails, the same
        // discipline as RowSort's label pin).
        XCTAssertEqual(SleepPreventionMode.never.menuLabel, "Don't prevent sleep")
        XCTAssertEqual(
            SleepPreventionMode.downloading.menuLabel,
            "Downloading: Prevent sleep while at least one torrent is in "
                + "the downloading state")
        XCTAssertEqual(SleepPreventionMode.downloadingOrSeeding.menuLabel,
                       "Downloading or Seeding")
        // The combo's option SET is exactly these three (the requirement
        // enumerates three; a fourth mode would silently join the ForEach).
        XCTAssertEqual(SleepPreventionMode.allCases,
                       [.never, .downloading, .downloadingOrSeeding])
    }

    func testRawValuesAreStableStrings() {
        // The persisted form: stable strings — renaming one orphans the
        // stored value (the field degrades to its default on the next
        // load), the same rule as TorrentStatusFilter/RowSort.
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
        // The documented mapping: isActive MINUS seeding — the downloading
        // state AND the transitional states that are active work toward
        // download completion (a re-check or move interrupted by sleep is
        // exactly what the setting exists to prevent).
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
                                 // (2026-12-27 pause/stop fix; not isActive)
            (nil, false),        // no fact yet — F4: unknown is not a guess
        ]
        for (state, expectedValue) in expected {
            XCTAssertEqual(
                SleepPreventionMode.downloading.preventsSleep(for: state),
                expectedValue,
                ".downloading mapping drifted for \(String(describing: state))")
        }
    }

    func testPredicateDownloadingOrSeedingModeMapping() {
        // The documented mapping: EXACTLY TorrentState.isActive — the
        // established "touches the network or disk" predicate (the same
        // one the footer's active count and the Active filter ride on).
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
        // Positive control tying the predicate to the house's own
        // definition: for every non-nil state, the mode's answer IS
        // isActive — the two cannot drift.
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
        // The aggregation philosophy: ANY row in the FULL library matching
        // the mode holds the condition — order-independent, nil states
        // inert, empty library false.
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
        // Default: .never (opt-in) — the fresh-suite load.
        XCTAssertEqual(store.load().sleepPreventionMode, .never)
        for mode in SleepPreventionMode.allCases {
            store.save(AppPreferences(sleepPreventionMode: mode))
            XCTAssertEqual(store.load().sleepPreventionMode, mode,
                           "mode \(mode) did not round-trip through the suite")
        }
    }

    @MainActor
    func testSleepModeChangeNeverClobbersOtherHolders() {
        // The SSOT pin extended to the new field (the same shape as
        // PreferencesCompositionTests.testWindowAndToolbarChangesNeverClobberEachOther):
        // the preferences window owns `sleepPreventionMode` +
        // `saveLocation`; the toolbar owns the three filter/sort fields.
        // A write through ANY holder must preserve the others' fields.
        let store = PreferencesStore(defaults: defaults)
        let loaded = store.load()
        let model = PreferencesModel(preferences: loaded, store: store)
        let vm = TorrentListViewModel(
            engine: FakeEngine(),
            savePathProvider: { self.savePath },
            preferences: loaded,
            preferencesStore: store)

        // 1. The window changes the sleep mode (its owned field).
        model.update(sleepPreventionMode: .downloadingOrSeeding)
        XCTAssertEqual(store.load().sleepPreventionMode, .downloadingOrSeeding,
                       "the window's update must persist the sleep mode")

        // 2. The toolbar writes AFTER — it must NOT clobber the sleep mode.
        vm.setNameFilter("mine")
        vm.setStatusFilter(.seeding)
        let afterToolbar = store.load()
        XCTAssertEqual(afterToolbar.sleepPreventionMode, .downloadingOrSeeding,
                       "the toolbar's write-through must NOT clobber the window's sleep-mode change")
        XCTAssertEqual(afterToolbar.nameFilter, "mine")

        // 3. The window changes saveLocation — it must preserve BOTH the
        //    toolbar's filters AND its own earlier sleep-mode change (the
        //    window's two owned fields never clobber each other either —
        //    both mutations merge against the store).
        let folder = URL(fileURLWithPath: "/tmp/ssot-sleep-folder")
        model.update(saveLocation: .folder(folder))
        let afterWindow = store.load()
        XCTAssertEqual(afterWindow.sleepPreventionMode, .downloadingOrSeeding,
                       "the window's saveLocation update must NOT clobber its own sleep-mode field")
        XCTAssertEqual(afterWindow.saveLocation, .folder(folder))
        XCTAssertEqual(afterWindow.nameFilter, "mine",
                       "the window's update must NOT clobber the toolbar's filter change")
        // The model's published copy converged from the store — the
        // watcher reads it, so it must never serve a stale mode.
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
        // 🔴 The lifecycle contract's heart: a polling watcher evaluates
        // every ~1 s; true→true must keep the ONE held assertion. A
        // stacking mutation (begin unconditionally on true) leaks one
        // assertion per tick and FAILS this test by name.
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
        // false→false AFTER the end: still no further calls.
        keeper.update(condition: false, reason: "downloading")
        XCTAssertEqual(runner.endedTokens.count, 1)
    }

    func testKeeperReleaseEndsHeldAssertionAndIsIdempotent() {
        // The quit-side rule: release ends whatever is held; a second
        // release (or one with nothing held) is a no-op — detach may run
        // after a true→false already ended it.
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
        // The quit→restart cycle: a begin AFTER a release works again
        // (the machine is reusable, not one-shot).
        keeper.update(condition: true, reason: "downloading")
        XCTAssertTrue(keeper.isHolding)
        XCTAssertEqual(runner.beganReasons.count, 2)
    }

    // MARK: 3. The controller wiring (real view model, FakeEngine)

    /// Builds a controller over a real `TorrentListViewModel` (FakeEngine)
    /// and a PreferencesModel over the ephemeral suite — the production
    /// wiring's shape, minus the process-wide holder (which is guarded off
    /// the test path in production).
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

        // A downloading torrent lands in the library.
        let id = try await vm.add(torrentData: Data("fake-torrent".utf8))
        let torrent = await wired.engine.torrent(id: id) as? FakeTorrent
        XCTAssertNotNil(torrent, "the fake engine must have the added torrent")
        torrent?.setStatus(makeFakeStatus(name: "downloader", state: .downloading))
        await vm.refreshStatuses()
        XCTAssertEqual(vm.rows.first?.state, .downloading)
        // The evaluation begins the assertion — with the mode's reason.
        controller.refresh()
        XCTAssertEqual(runner.beganReasons,
                       [SleepPreventionController.reasonText(for: .downloading)])

        // 🔴 FILTER INDEPENDENCE (the global-state seam): a name filter
        // that hides EVERY row empties visibleRows — the assertion must
        // NOT end (the download is still running; the footer's tweak rule
        // applies here too). Rewiring refresh() to visibleRows fails the
        // next two lines.
        vm.setNameFilter("no-such-name-matches-this")
        XCTAssertTrue(vm.visibleRows.isEmpty,
                      "pre-condition sanity: the filter hides every row")
        controller.refresh()
        XCTAssertEqual(runner.beganReasons.count, 1,
                       "a hiding filter must NOT end the assertion — the seam reads rows, not visibleRows")
        XCTAssertEqual(runner.endedTokens.count, 0)

        // The library goes quiet (seeding, under .downloading mode): the
        // condition falls and the assertion ends.
        vm.setNameFilter("")
        torrent?.setStatus(makeFakeStatus(name: "downloader", state: .seeding))
        await vm.refreshStatuses()
        controller.refresh()
        XCTAssertEqual(runner.endedTokens.count, 1,
                       "true→false through the wiring must end the assertion")

        // The user switches the mode to .downloadingOrSeeding in Settings:
        // seeding now matches — the next evaluation begins AGAIN (the
        // machine is reusable; the mode is re-read live from the published
        // preferences).
        wired.preferences.update(sleepPreventionMode: .downloadingOrSeeding)
        controller.refresh()
        XCTAssertEqual(runner.beganReasons.count, 2,
                       "a mode change must take effect on the next evaluation")
        XCTAssertEqual(runner.endedTokens.count, 1)
    }

    @MainActor
    func testControllerStartEvaluatesSynchronouslyAndDetachStopsResurrection() async throws {
        // start()'s synchronous first evaluation: a relaunch with
        // downloading torrents holds IMMEDIATELY (no 1 s timer gap) — the
        // bootstrap wires the controller after the library restore for
        // exactly this.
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

        // detach() is the quit path: the assertion is released, the timer
        // stopped, and a late in-flight evaluation must NOT resurrect it
        // (the isDetached guard).
        controller.detach()
        XCTAssertEqual(runner.endedTokens.count, 1,
                       "detach must release the held assertion")
        controller.refresh() // would re-begin without the guard
        XCTAssertEqual(runner.beganReasons.count, 1,
                       "an evaluation after detach must not resurrect the assertion")
        controller.detach() // idempotent
        XCTAssertEqual(runner.endedTokens.count, 1)
    }

    // MARK: - Idle-CPU gating (2026-12-27 requirement)
    //
    // The setting-gated poll (SleepPrevention.swift's file header records
    // the reading): the 5 s timer runs ONLY while the SETTING is one of the
    // two enabling values — or while an assertion is still held and needs
    // releasing. .never (the default) runs NO timer; a Settings-window mode
    // change wakes the gate IMMEDIATELY via the preferences subscription
    // (the 5 s poll is the backstop, not the mechanism, for setting
    // changes). These pins assert the gate's DECISION (isPolling), never
    // timer timing.

    @MainActor
    func testSleepPollIntervalIs5Seconds() {
        // The cadence pin (1 s -> 5 s, the requirement's number).
        XCTAssertEqual(SleepPreventionController.pollInterval, 5.0,
                       "the sleep-prevention poll must run at 5 s — the "
                       + "requirement's new cadence (was 1 s)")
    }

    @MainActor
    func testPollGateTruthTableOverSettings() async throws {
        // .never: start() evaluates synchronously but arms NO timer — the
        // big idle win (the default setting).
        let neverWired = try makeWiredController(
            runner: RecordingAssertionRunner(), mode: .never)
        neverWired.controller.start()
        XCTAssertFalse(neverWired.controller.isPolling,
                       ".never runs NO poll timer — the setting gate")
        neverWired.controller.detach()

        // The two enabling values arm the timer EVEN with an empty library:
        // the poll IS the detection mechanism for the transition INTO the
        // enabled states — a design that polled only while the condition
        // already held could never detect its own start (the file header's
        // non-self-defeating argument).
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
        // The wake subscription: a .never library runs no timer, so WITHOUT
        // the wake a flip to .downloading could never re-arm — the gate
        // would starve. The subscription makes the flip effective IMMEDIATELY
        // (bounded poll below gives the Task hop margin; a mutation that
        // drops the subscription fails HERE, by name).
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
        // The release side of the gate: an assertion held under .downloading
        // keeps the poll armed EVEN AFTER the setting flips to .never, until
        // the next evaluation releases it — then the gate cancels the timer
        // in the same pass. A held-then-.never library converges to
        // no-assertion + no-timer without depending on any wake path.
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

        // The setting flips to .never while the assertion is held.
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
        // The two active modes' reasons are distinct (an assertion's reason
        // is the debugging record of WHY it was begun).
        XCTAssertNotEqual(
            SleepPreventionController.reasonText(for: .downloading),
            SleepPreventionController.reasonText(for: .downloadingOrSeeding))
    }

    // MARK: The light real-runner probe (what it proves / cannot prove — see the file header)

    func testSystemRunnerBeginsAndEndsARealActivity() {
        // PROVES: the macOS 27 SDK accepts `[.background,
        // .idleSystemSleepDisabled]` (no trap/exception), beginActivity
        // returns a token object, endActivity pairs with it — twice
        // (repeatable pairing). The assertion lives in the TEST process
        // for microseconds and is ended before the test returns.
        // CANNOT PROVE: that system sleep is actually prevented —
        // unobservable headlessly; that is user-eyeball (documented
        // residual).
        let runner = SystemSleepAssertionRunner()
        let token = runner.begin(reason: "LittleTorrent XCTest probe — sleep prevention")
        XCTAssertNotNil(token.native, "beginActivity must return a token object")
        XCTAssertTrue(token.native is NSObject,
                      "positive control: the token is an NSObject (the SDK's id <NSObject> import)")
        runner.end(token) // must not crash; the assertion is released

        // A second pair: distinct tokens, repeatable begin/end.
        let token2 = runner.begin(reason: "LittleTorrent XCTest probe — second pair")
        XCTAssertFalse(token2 === token, "each begin returns a distinct token")
        runner.end(token2)
    }
}