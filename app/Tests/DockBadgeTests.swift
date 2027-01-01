import AppKit
import XCTest
@testable import LittleTorrent

// Dock badge: the pure text derivation (DockBadgeText), the controller
// over a RECORDING fake tile (dedupe, hide-on-zero, filter-independence,
// synchronous first evaluation, detach no-resurrection), and the geometry
// pins. Badge updates ride the view model's EXISTING rows publisher — no
// direct refresh() call, no timer.
//
// Test isolation: NO test touches the real dock — the controller tests
// inject the recording fake, and the production wiring is guarded off the
// test path. The real tile is never probed: a dock probe would VISIBLY
// mutate the user's real dock icon from inside the test process. Every
// UserDefaults touch is an ephemeral `UserDefaults(suiteName:)` suite —
// never `.standard`.

// MARK: - Recording fake tile

/// Records every setBadge argument (nil = clear) and every detach.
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

    var shownStrings: [String] { badgeCalls.compactMap { $0 } }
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

    // MARK: The pure text derivation

    func testBadgeTextHiddenWhenBothRatesZero() {
        // Negative inputs are defensive (the engine never reports them) —
        // treated as zero, never as activity.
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
        // Only that side's line — a zero alongside live activity would
        // state the zero as activity.
        XCTAssertEqual(DockBadgeText.text(downloadRate: 1_572_864, uploadRate: 0),
                       "↓ 1.5 MB/s")
    }

    func testBadgeTextUploadOnlyShowsOnlyTheUploadLine() {
        XCTAssertEqual(DockBadgeText.text(downloadRate: 0, uploadRate: 348_160),
                       "↑ 340.0 KB/s")
    }

    func testBadgeTextBothRatesStackTwoLines() {
        // Two lines, download FIRST (the footer's order).
        XCTAssertEqual(
            DockBadgeText.text(downloadRate: 1_572_864, uploadRate: 348_160),
            "↓ 1.5 MB/s\n↑ 340.0 KB/s")
        XCTAssertEqual(DockBadgeText.lineSeparator, "\n",
                       "the separator is the line break the view splits on")
    }

    func testBadgeTextReusesHouseSpeedFormatter() {
        // The divergence pin: every badge segment IS speedText's output,
        // so badge and row/footer text can never drift.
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
        XCTAssertEqual(DockBadgeText.text(downloadRate: 1, uploadRate: 0),
                       "↓ 1 B/s")
    }

    // MARK: The controller over a real view model + fake tile

    /// A REAL view model (FakeEngine) + real preferences model over the
    /// ephemeral suite + recording tile — the production wiring's shape,
    /// minus the process-wide holder.
    @MainActor
    private func makeWiredController() throws
        -> (controller: DockBadgeController,
            viewModel: TorrentListViewModel,
            preferences: PreferencesModel,
            tile: RecordingBadgeTile,
            engine: FakeEngine) {
        let store = PreferencesStore(defaults: defaults)
        let engine = FakeEngine()
        let viewModel = TorrentListViewModel(
            engine: engine,
            savePathProvider: { self.savePath },
            preferences: store.load(),
            preferencesStore: store)
        let preferences = PreferencesModel(preferences: store.load(),
                                           store: store)
        let tile = RecordingBadgeTile()
        let controller = DockBadgeController(viewModel: viewModel,
                                             preferencesModel: preferences,
                                             tile: tile)
        return (controller, viewModel, preferences, tile, engine)
    }

    /// The sink hop is async, so wiring tests wait for the recorder —
    /// never on a fixed sleep.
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
        // An idle library's first evaluation dedupes against the initial
        // hidden state: ZERO tile calls.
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
        // Updates ride the EXISTING refresh path only — no direct
        // refresh(), no timer. A mutation that drops the rows
        // subscription fails here, by name.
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
        // A relaunch whose library already carries rates shows the badge
        // IMMEDIATELY — no publisher gap.
        let wired = try makeWiredController()
        let id = try await wired.viewModel.add(
            torrentData: Data("fake-torrent".utf8))
        let torrent = await wired.engine.torrent(id: id) as? FakeTorrent
        torrent?.setStatus(makeFakeStatus(
            name: "seeder", state: .seeding,
            downloadRate: 0, uploadRate: 348_160))
        await wired.viewModel.refreshStatuses()

        wired.controller.start()
        // No await between start() and the check: the first evaluation is
        // synchronous on the main actor.
        XCTAssertEqual(wired.tile.badgeCalls, ["↑ 340.0 KB/s"],
                       "start() must evaluate synchronously — the upload "
                       + "line shows immediately")
        wired.controller.detach()
    }

    @MainActor
    func testSameRatesTwiceIsOneCall() async throws {
        // A row change that does NOT change the rates (a rename) still
        // fires the publisher, but the identical string must not re-call
        // the tile.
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

        // The rename: rows CHANGE (the publisher fires), the rates do not.
        torrent?.setStatus(makeFakeStatus(
            name: "renamed", state: .downloading,
            downloadRate: 1_572_864, uploadRate: 348_160))
        await wired.viewModel.refreshStatuses()
        _ = await waitUntil({ wired.viewModel.rows.first?.name == "renamed" },
                            timeout: 0.5)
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
        // Rates fall to zero -> EXACTLY ONE clear; further zero-rate
        // evaluations add none (the dedupe again).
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

        torrent?.setStatus(makeFakeStatus(
            name: "downloader", state: .seeding,
            downloadRate: 0, uploadRate: 0))
        await wired.viewModel.refreshStatuses()
        let cleared = await waitUntil({ wired.tile.clearCount == 1 })
        XCTAssertTrue(cleared, "the badge must clear when both rates hit zero")
        XCTAssertEqual(wired.tile.badgeCalls,
                       ["↓ 1.5 MB/s\n↑ 340.0 KB/s", nil],
                       "exactly one show, then exactly one clear")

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
        // The controller reads globalTotals (rows), NEVER visibleRows —
        // a filter that hides every torrent must NOT touch the badge (the
        // transfers are still running).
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
    func testPreferenceOffNeverTouchesTheTile() async throws {
        // showDockOverlay off from the start: however many evaluations
        // happen, the tile is never called — the badge is never
        // installed, and no detach is needed.
        let wired = try makeWiredController()
        wired.preferences.update(showDockOverlay: false)
        wired.controller.start()
        let id = try await wired.viewModel.add(
            torrentData: Data("fake-torrent".utf8))
        let torrent = await wired.engine.torrent(id: id) as? FakeTorrent
        XCTAssertNotNil(torrent, "the fake engine must have the added torrent")
        torrent?.setStatus(makeFakeStatus(
            name: "downloader", state: .downloading,
            downloadRate: 1_572_864, uploadRate: 348_160))
        await wired.viewModel.refreshStatuses()
        wired.controller.refresh()
        wired.controller.refresh()
        _ = await waitUntil({ false }, timeout: 0.3)
        XCTAssertEqual(wired.tile.badgeCalls, [],
                       "with the preference off the tile must never be "
                       + "called — no badge is ever installed")
        XCTAssertEqual(wired.tile.detachCount, 0,
                       "nothing was shown, so there is nothing to detach")
        wired.controller.detach()
    }

    @MainActor
    func testPreferenceFlipOffDetachesAndFlipOnReinstalls() async throws {
        // A Settings flip applies IMMEDIATELY via the preferences
        // subscription — no restart: off detaches the tile (system icon
        // restored) and further evaluations stay quiet; on shows the
        // badge again.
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
        let landed = await waitUntil({ !wired.tile.badgeCalls.isEmpty })
        XCTAssertTrue(landed, "precondition: the badge landed")

        wired.preferences.update(showDockOverlay: false)
        let detached = await waitUntil({ wired.tile.detachCount == 1 })
        XCTAssertTrue(detached,
                      "flipping the preference off must detach the tile — "
                      + "no restart")
        wired.controller.refresh()
        wired.controller.refresh()
        XCTAssertEqual(wired.tile.badgeCalls.count, 1,
                       "while off, evaluations must not re-show the badge")

        wired.preferences.update(showDockOverlay: true)
        let reinstalled = await waitUntil({ wired.tile.badgeCalls.count == 2 })
        XCTAssertTrue(reinstalled,
                      "flipping the preference on must show the badge again "
                      + "— no restart")
        XCTAssertEqual(wired.tile.badgeCalls.last,
                       "↓ 1.5 MB/s\n↑ 340.0 KB/s",
                       "the reinstalled badge carries the live rates")
        wired.controller.detach()
    }

    @MainActor
    func testDetachTearsDownAndPreventsResurrection() async throws {
        // Detach tears the tile down ONCE (idempotent), and a later
        // evaluation must NOT resurrect the badge.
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

        // The rate moves AFTER teardown so the derived string DIFFERS —
        // only the no-resurrection GUARD (not the dedupe) can keep the
        // tile quiet.
        torrent?.setStatus(makeFakeStatus(
            name: "downloader", state: .downloading,
            downloadRate: 524_288, uploadRate: 0))
        await wired.viewModel.refreshStatuses()
        // The cancelled subscription must not schedule an evaluation at
        // all (margin for any stray Task).
        _ = await waitUntil({ false }, timeout: 0.3)
        let callsAfterDetach = wired.tile.badgeCalls.count

        wired.controller.refresh()
        XCTAssertEqual(wired.tile.badgeCalls.count, callsAfterDetach,
                       "an evaluation after detach must not resurrect the "
                       + "badge — the guard, not the dedupe (the derived "
                       + "string differs now)")
    }

    @MainActor
    func testRateChangeReplacesTheBadgeString() async throws {
        // The dedupe's complement: a different rate is a different string
        // — the badge tracks the live rate, not a one-shot indicator.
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

    // MARK: The badge geometry — size, band proportion, width fit

    func testBadgeFontSizeIsAtLeast150PercentOfTheOriginalDerivation() {
        // Written against the ORIGINAL inline derivation
        // (max(8, H*0.15) * 0.85) as literals: reverting any factor fails
        // here. Heights start at 56: the >= 150% guarantee only holds
        // above ~53.4 pt, where the original still scales with the factor;
        // real dock tiles (~64-128 pt) are all above the line.
        for height: CGFloat in [56, 64, 96, 128, 192, 256] {
            let original = max(8.0, height * 0.15) * 0.85
            XCTAssertGreaterThanOrEqual(
                DockBadgeGeometry.fontSize(tileHeight: height),
                original * 1.5,
                "H=\(height): badge text must stay >= 150% of the "
                + "original size (the legibility floor)")
        }
    }

    func testBadgeBandStaysABandNotATileTakeover() {
        // The band stays a strip at the bottom of the tile (~54% for two
        // lines at the current factors); a factor of 0.30 would push it to
        // ~72% — a full takeover.
        for height: CGFloat in [36, 48, 56, 64, 96, 128, 256] {
            let twoLines = DockBadgeGeometry.bandHeight(
                tileHeight: height, lineCount: 2)
            XCTAssertLessThanOrEqual(twoLines, height * 0.55,
                                     "H=\(height): two-line band must stay "
                                     + "under 55% of the tile")
            let oneLine = DockBadgeGeometry.bandHeight(
                tileHeight: height, lineCount: 1)
            XCTAssertLessThanOrEqual(oneLine, height * 0.55,
                                     "H=\(height): one-line band must stay "
                                     + "under 55% of the tile")
        }
    }

    func testLongestRealisticStringsFitTheTileWidthWithMildCondensing() {
        // The longest realistic badge line (12 chars) at the NEW font size
        // must fit the tile width once condensed, and the condensing must
        // stay mild (>= 0.7x) — a squashed string is unreadable chrome.
        let longest = ["↓ 999.9 MB/s", "↑ 999.9 MB/s",
                       "↓ 1023 B/s", "↑ 340.0 KB/s"]
        for height: CGFloat in [48, 64, 96, 128, 256] {
            let font = NSFont.boldSystemFont(
                ofSize: DockBadgeGeometry.fontSize(tileHeight: height))
            for string in longest {
                let width = (string as NSString)
                    .size(withAttributes: [.font: font]).width
                let scale = DockBadgeGeometry.textScaleFit(
                    textWidth: width, tileWidth: height)
                XCTAssertLessThanOrEqual(width * scale, height + 0.5,
                                         "H=\(height) \(string): the line "
                                         + "must fit the tile width")
                XCTAssertGreaterThanOrEqual(scale, 0.7,
                                            "H=\(height) \(string): "
                                            + "condensing must stay mild")
            }
        }
    }

    func testTextScaleFitCondensesOnlyWhenTheLineExceedsTheTile() {
        // At-or-under the tile width the scale is exactly 1.0 (no
        // gratuitous squashing); over it, the exact fit fraction.
        XCTAssertEqual(DockBadgeGeometry.textScaleFit(textWidth: 40,
                                                      tileWidth: 128), 1.0)
        XCTAssertEqual(DockBadgeGeometry.textScaleFit(textWidth: 128,
                                                      tileWidth: 128), 1.0)
        XCTAssertEqual(DockBadgeGeometry.textScaleFit(textWidth: 256,
                                                      tileWidth: 128), 0.5)
        XCTAssertEqual(DockBadgeGeometry.textScaleFit(textWidth: 100,
                                                      tileWidth: 0), 1.0,
                       "a zero-width tile must not divide by zero")
    }
}