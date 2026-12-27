import XCTest
@testable import LittleTorrent

// Dock-badge XCTest surface (enhancement, 2026-12-27: "Add overlays over
// the dock icon, like Transmission does, showing the global download/
// upload speeds (if they are non-zero)...").
//
// The three layers, tested at the right seam (the house pattern: pure
// derivations + thin platform wrappers — the SleepPreventionTests shape):
//  1. `DockBadgeText` — the PURE string derivation: both-zero -> nil
//     (hidden), one-sided -> that side's line only, both -> two lines;
//     every segment reuses `RowPresentation.speedText` (the badge can
//     never diverge from the row/footer text).
//  2. `DockBadgeController` over a RECORDING fake tile — the dedupe
//     (same string twice -> ONE call), hide-on-zero (exactly one clear),
//     show-on-nonzero (exact string), the filter-independence of the
//     globalTotals seam, the synchronous first evaluation at start(),
//     and the detach no-resurrection guard.
//  3. The wiring proof: badge updates ride the view model's EXISTING
//     rows publisher (refreshStatuses -> merge -> @Published -> sink)
//     with NO direct refresh() call and NO timer — the bounded-wait test
//     `testBadgeUpdatesRideTheRowsPublisherWithNoTimer` is the pin.
//
// 🔴 F12 discipline: NO test here touches the real dock — the controller
// tests inject the recording fake; the production wiring is guarded off
// the test path in AppSessionHolder.bootstrap (PreferencesHolder.isTestPath
// — a hosted XCTest run launches the REAL app, so a test-driven torrent
// must never mutate the real dock icon; the same discipline as the
// sleep-prevention and library-restore guards). The REAL tile
// (DockTileBadgeTile / DockBadgeView) is therefore NOT probed by any test
// — unlike the sleep runner's light probe, a dock probe would VISIBLY
// mutate the user's real dock icon (contentView install/removal) from
// inside the hosted test process; the structural proof (the seam records
// the exact strings the real tile would set) + the user's eyeball is the
// documented rendering ceiling (TCC blocks screenshots/UI scripting on
// this host).
//
// Every UserDefaults touch is an ephemeral `UserDefaults(suiteName:)`
// suite — never `.standard` (the view models here are built over such a
// store, the SleepPreventionTests shape).

// MARK: - Recording fake tile

/// The seam's injected double: records every setBadge argument (nil =
/// clear) and every detach. No system dock state is touched by any test.
@MainActor
private final class RecordingBadgeTile: DockBadgeTile {
    private(set) var badgeCalls: [String?] = []
    private(set) var detachCount = 0

    func setBadge(_ text: String?) {
        badgeCalls.append(text)
    }

    func detach() {
        detachCount += 1
    }

    /// The non-nil calls (the "shown" strings), for readable assertions.
    var shownStrings: [String] { badgeCalls.compactMap { $0 } }
    /// How many times the tile was asked to CLEAR (nil).
    var clearCount: Int { badgeCalls.filter { $0 == nil }.count }
}

// MARK: - Tests

final class DockBadgeTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.littorrent.tests.dock-badge-\(UUID().uuidString)"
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

    private let savePath = URL(fileURLWithPath: "/tmp/lt-xctest-dock-badge")

    // MARK: 1. The pure text derivation

    func testBadgeTextHiddenWhenBothRatesZero() {
        // The requirement's "(if they are non-zero)": BOTH rates zero ->
        // nil (the controller clears the overlay). Negative inputs are
        // defensive (the engine never reports them; speedText clamps to 0
        // for display) — treated as zero, never as activity.
        XCTAssertNil(DockBadgeText.text(downloadRate: 0, uploadRate: 0),
                     "both zero must hide the badge")
        XCTAssertNil(DockBadgeText.text(downloadRate: -5, uploadRate: 0),
                     "a negative rate is not activity — hidden")
        XCTAssertNil(DockBadgeText.text(downloadRate: 0, uploadRate: -3),
                     "a negative rate is not activity — hidden")
        XCTAssertNil(DockBadgeText.text(downloadRate: -1, uploadRate: -1),
                     "both negative — hidden")
    }

    func testBadgeTextDownloadOnlyShowsOnlyTheDownloadLine() {
        // One side zero -> ONLY that side's line: "↓ 0 B/s" alongside a
        // live upload would state a zero as if it were activity.
        // 1_572_864 B/s = 1.5 MB/s under the house formatter.
        XCTAssertEqual(DockBadgeText.text(downloadRate: 1_572_864, uploadRate: 0),
                       "↓ 1.5 MB/s")
    }

    func testBadgeTextUploadOnlyShowsOnlyTheUploadLine() {
        // 348_160 B/s = 340.0 KB/s under the house formatter.
        XCTAssertEqual(DockBadgeText.text(downloadRate: 0, uploadRate: 348_160),
                       "↑ 340.0 KB/s")
    }

    func testBadgeTextBothRatesStackTwoLines() {
        // The both-non-zero case: two lines, download FIRST (the footer's
        // order), joined by the documented separator.
        XCTAssertEqual(
            DockBadgeText.text(downloadRate: 1_572_864, uploadRate: 348_160),
            "↓ 1.5 MB/s\n↑ 340.0 KB/s")
        XCTAssertEqual(DockBadgeText.lineSeparator, "\n",
                       "the separator is the line break the view splits on")
    }

    func testBadgeTextReusesHouseSpeedFormatter() {
        // The divergence pin: EVERY segment of the badge string IS the
        // house formatter's output — badge text and row/footer text can
        // never drift (the requirement's single-formatter rule). The
        // boundary case (1 B/s) pins the formatter's low end through the
        // badge too.
        let rates = [1, 1023, 1024, 1_572_864, 348_160, 1_073_741_824]
        for rate in rates {
            let down = DockBadgeText.text(downloadRate: rate, uploadRate: 0)
            XCTAssertEqual(down, "↓ " + RowPresentation.speedText(rate),
                           "download segment drifted from speedText for \(rate)")
            let up = DockBadgeText.text(downloadRate: 0, uploadRate: rate)
            XCTAssertEqual(up, "↑ " + RowPresentation.speedText(rate),
                           "upload segment drifted from speedText for \(rate)")
            let both = DockBadgeText.text(downloadRate: rate, uploadRate: rate)
            XCTAssertTrue(both!.contains(RowPresentation.speedText(rate)),
                          "both-rate badge must contain the formatter's text")
        }
        // The boundary: 1 B/s renders through the badge as the formatter
        // renders it ("1 B/s").
        XCTAssertEqual(DockBadgeText.text(downloadRate: 1, uploadRate: 0),
                       "↓ 1 B/s")
    }

    // MARK: 2/3. The controller over a real view model + fake tile

    /// Builds a controller over a REAL `TorrentListViewModel` (FakeEngine)
    /// and a recording tile — the production wiring's shape, minus the
    /// process-wide holder (guarded off the test path in production).
    @MainActor
    private func makeWiredController() throws
        -> (controller: DockBadgeController,
            viewModel: TorrentListViewModel,
            tile: RecordingBadgeTile,
            engine: FakeEngine) {
        let store = PreferencesStore(defaults: defaults)
        let engine = FakeEngine()
        let viewModel = TorrentListViewModel(
            engine: engine,
            savePathProvider: { self.savePath },
            preferences: store.load(),
            preferencesStore: store)
        let tile = RecordingBadgeTile()
        let controller = DockBadgeController(viewModel: viewModel, tile: tile)
        return (controller, viewModel, tile, engine)
    }

    /// The bounded wait for the publisher's Task hop (the house pattern —
    /// `testModeChangeFromNeverWakesThePollGate`): the sink hop is async,
    /// so wiring tests wait for the recorder, never on a fixed sleep.
    @MainActor
    private func waitUntil(
        _ condition: () -> Bool, timeout: TimeInterval = 2
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    @MainActor
    func testIdleLibrarySetsNoBadgeAtAll() async throws {
        // The initial state is "hidden" (nil) — an idle library's first
        // evaluation dedupes against it: ZERO tile calls (the tile is not
        // even asked to clear what was never shown).
        let wired = try makeWiredController()
        wired.controller.start()
        // Let any scheduled sink Task land — it must stay a no-op.
        _ = await waitUntil({ false }, timeout: 0.3)
        XCTAssertEqual(wired.tile.badgeCalls, [],
                       "an idle library must never call the tile")
        wired.controller.detach()
    }

    @MainActor
    func testBadgeUpdatesRideTheRowsPublisherWithNoTimer() async throws {
        // 🔴 THE no-new-timer proof: the badge updates through the
        // EXISTING refresh path ONLY — add + a rate-bearing status +
        // refreshStatuses() (the view model's own merge), and the sink
        // lands the badge with NO direct controller.refresh() call and no
        // timer of any kind (the controller owns none — structural). A
        // mutation that drops the rows subscription fails HERE, by name.
        let wired = try makeWiredController()
        wired.controller.start()
        let id = try await wired.viewModel.add(
            torrentData: Data("fake-torrent".utf8))
        let torrent = await wired.engine.torrent(id: id) as? FakeTorrent
        XCTAssertNotNil(torrent, "the fake engine must have the added torrent")
        torrent?.setStatus(makeFakeStatus(
            name: "downloader", state: .downloading,
            downloadRate: 1_572_864, uploadRate: 348_160))
        await wired.viewModel.refreshStatuses()
        // The publisher's Task hop lands the badge — bounded wait, exact
        // string (the pure function's both-rates output).
        let landed = await waitUntil({ !wired.tile.badgeCalls.isEmpty })
        XCTAssertTrue(landed,
                      "the badge must arrive through the rows publisher "
                      + "alone — no direct refresh(), no timer")
        XCTAssertEqual(wired.tile.badgeCalls,
                       ["↓ 1.5 MB/s\n↑ 340.0 KB/s"])
        wired.controller.detach()
    }

    @MainActor
    func testStartEvaluatesSynchronously() async throws {
        // start()'s synchronous first evaluation (the SleepPrevention
        // controller's contract): a relaunch whose library already
        // carries rates shows the badge IMMEDIATELY — no publisher gap.
        let wired = try makeWiredController()
        let id = try await wired.viewModel.add(
            torrentData: Data("fake-torrent".utf8))
        let torrent = await wired.engine.torrent(id: id) as? FakeTorrent
        torrent?.setStatus(makeFakeStatus(
            name: "seeder", state: .seeding,
            downloadRate: 0, uploadRate: 348_160))
        await wired.viewModel.refreshStatuses()

        wired.controller.start()
        // NO await between start() and the tile call: the first evaluation
        // is synchronous on the main actor.
        XCTAssertEqual(wired.tile.badgeCalls, ["↑ 340.0 KB/s"],
                       "start() must evaluate synchronously — the upload "
                       + "line shows immediately")
        wired.controller.detach()
    }

    @MainActor
    func testSameRatesTwiceIsOneCall() async throws {
        // 🔴 THE dedupe pin: a row change that does NOT change the rates
        // (a rename) still fires the rows publisher — but the badge
        // string is identical, so the tile must NOT be called again
        // (string-equality dedupe at the seam). A mutation that drops the
        // dedupe fails HERE, by name.
        let wired = try makeWiredController()
        wired.controller.start()
        let id = try await wired.viewModel.add(
            torrentData: Data("fake-torrent".utf8))
        let torrent = await wired.engine.torrent(id: id) as? FakeTorrent
        torrent?.setStatus(makeFakeStatus(
            name: "first", state: .downloading,
            downloadRate: 1_572_864, uploadRate: 348_160))
        await wired.viewModel.refreshStatuses()
        let landed = await waitUntil({ !wired.tile.badgeCalls.isEmpty })
        XCTAssertTrue(landed, "precondition: the badge landed")
        XCTAssertEqual(wired.tile.badgeCalls.count, 1)

        // The rename: rows CHANGE (the publisher fires), the rates do
        // not — one call total, forever.
        torrent?.setStatus(makeFakeStatus(
            name: "renamed", state: .downloading,
            downloadRate: 1_572_864, uploadRate: 348_160))
        await wired.viewModel.refreshStatuses()
        _ = await waitUntil({ wired.viewModel.rows.first?.name == "renamed" },
                            timeout: 0.5)
        // Direct re-evaluations with unchanged totals: still one call.
        wired.controller.refresh()
        wired.controller.refresh()
        XCTAssertEqual(wired.tile.badgeCalls.count, 1,
                       "the same badge string twice must be a no-op at "
                       + "the seam — the rename fired the publisher but "
                       + "the dedupe suppressed the tile call")
        wired.controller.detach()
    }

    @MainActor
    func testHideOnZeroClearsExactlyOnce() async throws {
        // The hide rule through the wiring: rates fall to zero -> EXACTLY
        // ONE clear (nil) call; further zero-rate evaluations add no
        // calls (the dedupe again). A mutation that drops the nil branch
        // of DockBadgeText.text (e.g. showing "↓ 0 B/s") fails HERE.
        let wired = try makeWiredController()
        wired.controller.start()
        let id = try await wired.viewModel.add(
            torrentData: Data("fake-torrent".utf8))
        let torrent = await wired.engine.torrent(id: id) as? FakeTorrent
        torrent?.setStatus(makeFakeStatus(
            name: "downloader", state: .downloading,
            downloadRate: 1_572_864, uploadRate: 348_160))
        await wired.viewModel.refreshStatuses()
        let landed = await waitUntil({ !wired.tile.badgeCalls.isEmpty })
        XCTAssertTrue(landed, "precondition: the badge landed")

        // The transfer ends: both rates zero.
        torrent?.setStatus(makeFakeStatus(
            name: "downloader", state: .seeding,
            downloadRate: 0, uploadRate: 0))
        await wired.viewModel.refreshStatuses()
        let cleared = await waitUntil({ wired.tile.clearCount == 1 })
        XCTAssertTrue(cleared, "the badge must clear when both rates hit zero")
        XCTAssertEqual(wired.tile.badgeCalls,
                       ["↓ 1.5 MB/s\n↑ 340.0 KB/s", nil],
                       "exactly one show, then exactly one clear")

        // Further zero-rate evaluations: still one clear.
        wired.controller.refresh()
        wired.controller.refresh()
        await wired.viewModel.refreshStatuses()
        _ = await waitUntil({ false }, timeout: 0.3)
        XCTAssertEqual(wired.tile.clearCount, 1,
                       "repeated zero-rate states must not re-clear")
        wired.controller.detach()
    }

    @MainActor
    func testFilterChangesNeverTouchTheBadge() async throws {
        // 🔴 The GLOBAL-STATE seam (LibraryTotals.swift's rule, extended
        // to the badge): the controller reads `globalTotals` (rows),
        // NEVER visibleRows — a filter that hides every torrent must NOT
        // touch the badge (the transfers are still running). The filter
        // setters do not change `rows`, so the publisher does not even
        // fire; a direct re-evaluation must still dedupe to the same
        // string.
        let wired = try makeWiredController()
        wired.controller.start()
        let id = try await wired.viewModel.add(
            torrentData: Data("fake-torrent".utf8))
        let torrent = await wired.engine.torrent(id: id) as? FakeTorrent
        torrent?.setStatus(makeFakeStatus(
            name: "downloader", state: .downloading,
            downloadRate: 1_572_864, uploadRate: 348_160))
        await wired.viewModel.refreshStatuses()
        let landed = await waitUntil({ !wired.tile.badgeCalls.isEmpty })
        XCTAssertTrue(landed, "precondition: the badge landed")
        let callsAtLanding = wired.tile.badgeCalls.count

        // A name filter hiding EVERY row, then a status filter the row
        // fails: visibleRows empties; the badge must not move.
        wired.viewModel.setNameFilter("no-such-name-matches-this")
        XCTAssertTrue(wired.viewModel.visibleRows.isEmpty,
                      "pre-condition sanity: the filter hides every row")
        wired.viewModel.setStatusFilter(.seeding)
        wired.controller.refresh()
        wired.controller.refresh()
        XCTAssertEqual(wired.tile.badgeCalls.count, callsAtLanding,
                       "filters must never touch the badge — the seam "
                       + "reads globalTotals (rows), never visibleRows")
        wired.controller.detach()
    }

    @MainActor
    func testDetachTearsDownAndPreventsResurrection() async throws {
        // The quit-path contract (the SleepPreventionController.detach
        // precedent): detach tears the tile down ONCE (idempotent), and a
        // later evaluation — direct OR through a publisher Task scheduled
        // before the cancel — must NOT resurrect the badge.
        let wired = try makeWiredController()
        wired.controller.start()
        let id = try await wired.viewModel.add(
            torrentData: Data("fake-torrent".utf8))
        let torrent = await wired.engine.torrent(id: id) as? FakeTorrent
        torrent?.setStatus(makeFakeStatus(
            name: "downloader", state: .downloading,
            downloadRate: 1_572_864, uploadRate: 348_160))
        await wired.viewModel.refreshStatuses()
        let landed = await waitUntil({ !wired.tile.badgeCalls.isEmpty })
        XCTAssertTrue(landed, "precondition: the badge landed")

        wired.controller.detach()
        XCTAssertEqual(wired.tile.detachCount, 1,
                       "detach must tear the tile down exactly once")
        wired.controller.detach()
        XCTAssertEqual(wired.tile.detachCount, 1,
                       "detach is idempotent — the quit path must never "
                       + "double-teardown")

        // The rate changes AFTER teardown: the library's totals now
        // derive a DIFFERENT string than the last applied one — only
        // the no-resurrection GUARD (not the dedupe) can keep the tile
        // quiet from here on. (A same-string re-evaluation would be
        // suppressed by the dedupe even with the guard removed — this
        // mutation-verified distinction is why the rate moves first.)
        torrent?.setStatus(makeFakeStatus(
            name: "downloader", state: .downloading,
            downloadRate: 524_288, uploadRate: 0))
        await wired.viewModel.refreshStatuses()
        // Publisher path: the cancelled subscription must not schedule an
        // evaluation at all (margin for any stray Task).
        _ = await waitUntil({ false }, timeout: 0.3)
        let callsAfterDetach = wired.tile.badgeCalls.count

        // Direct evaluation after detach: the guard blocks even a
        // DIFFERENT string.
        wired.controller.refresh()
        XCTAssertEqual(wired.tile.badgeCalls.count, callsAfterDetach,
                       "an evaluation after detach must not resurrect the "
                       + "badge — the guard, not the dedupe (the derived "
                       + "string differs now)")
    }

    @MainActor
    func testRateChangeReplacesTheBadgeString() async throws {
        // The changing-rate case (the dedupe's complement): a DIFFERENT
        // rate is a DIFFERENT string -> the tile is called again with the
        // new exact string (show-on-nonzero keeps tracking the live
        // rate — the badge is not a one-shot indicator).
        let wired = try makeWiredController()
        wired.controller.start()
        let id = try await wired.viewModel.add(
            torrentData: Data("fake-torrent".utf8))
        let torrent = await wired.engine.torrent(id: id) as? FakeTorrent
        torrent?.setStatus(makeFakeStatus(
            name: "downloader", state: .downloading,
            downloadRate: 1_572_864, uploadRate: 0))
        await wired.viewModel.refreshStatuses()
        let landed = await waitUntil({ !wired.tile.badgeCalls.isEmpty })
        XCTAssertTrue(landed, "precondition: the badge landed")

        torrent?.setStatus(makeFakeStatus(
            name: "downloader", state: .downloading,
            downloadRate: 5_242_880, uploadRate: 102_400))
        await wired.viewModel.refreshStatuses()
        let replaced = await waitUntil({ wired.tile.badgeCalls.count == 2 })
        XCTAssertTrue(replaced, "a rate change must re-call the tile")
        XCTAssertEqual(wired.tile.badgeCalls,
                       ["↓ 1.5 MB/s", "↓ 5.0 MB/s\n↑ 100.0 KB/s"])
        wired.controller.detach()
    }
}