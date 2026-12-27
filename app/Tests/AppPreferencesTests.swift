import XCTest
@testable import LittleTorrent

// The preferences model + persistence are PURE logic — ephemeral
// UserDefaults suites only (the hosted test run launches the real
// app; `.standard` writes would pollute the real preferences domain and
// make tests order-dependent). Every suite is a fresh UUID name, created
// in setUp and fully removed in tearDown — domain AND the on-disk plist
// (removePersistentDomain alone leaves the file behind).
//
// Durability verdict, measured: a second store instance seeing the saved
// value is NOT mutation-sensitive — instances share the daemon's state,
// so it passes even with flush() dropped. An on-disk-plist check was
// tried and REJECTED: cfprefsd's disk writes are phase-dependent and
// non-deterministic (the identical write+flush landed at 1.83 s, 6.17 s,
// and never within 12 s across runs), and synchronize() does not
// accelerate them. No honest in-process check can distinguish "flush()
// called" from "flush() dropped" here, so that mutation is reported as
// NOT caught rather than papered over. `testFlushDurability` pins what
// IS provable: the cross-instance read path over a saved suite.

final class AppPreferencesTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.littorrent.tests.app-prefs-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        // A nil suite means the daemon rejected the name — fail loudly
        // rather than skip silently.
        XCTAssertNotNil(defaults, "ephemeral suite \(suiteName ?? "<nil>") could not be created")
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        // Remove the domain, give any in-flight daemon write a moment,
        // then remove the on-disk plist (removePersistentDomain alone
        // leaves it). Known residue: the daemon may recreate an EMPTY
        // plist after cleanup — inert, UUID-named, never the app's real
        // domain (test isolation holds).
        defaults?.removePersistentDomain(forName: suiteName)
        Thread.sleep(forTimeInterval: 0.15)
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suiteName ?? "<nil>").plist")
        try? FileManager.default.removeItem(at: plist)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: defaults

    func testDefaultsWhenKeysAbsent() {
        let store = PreferencesStore(defaults: defaults)
        let loaded = store.load()

        // Pinning the exact expression catches a default that drifts to
        // another folder.
        XCTAssertEqual(
            loaded.saveLocation,
            .folder(AppEnvironment.resolveDownloadsDirectory()
                ?? FileManager.default.homeDirectoryForCurrentUser),
            "default saveLocation is not the F9 Downloads-or-home pattern")
        let home = FileManager.default.homeDirectoryForCurrentUser
        if case let .folder(url) = loaded.saveLocation {
            XCTAssertTrue(url.path.hasPrefix(home.path),
                          "default save location \(url.path) is not under the home directory")
        } else {
            XCTFail("default save location is not a folder: \(loaded.saveLocation)")
        }

        XCTAssertEqual(loaded.nameFilter, "", "default nameFilter must be empty")
        XCTAssertEqual(loaded.statusFilter, .all, "default statusFilter must be .all")
        XCTAssertEqual(loaded.rowSort, .none, "default rowSort must be .none")
        XCTAssertEqual(loaded.sleepPreventionMode, .never,
                       "default sleepPreventionMode must be .never (opt-in)")
        // The single-defaults-place pin: an old blob without the keys must
        // decode to the documented defaults (3 downloads / unlimited
        // seeds), never degrade.
        XCTAssertEqual(loaded.queueLimits,
                       QueueLimits(maxActiveDownloads: 3, maxActiveSeeds: nil),
                       "an old blob without the queue-limit keys must decode "
                       + "to the documented defaults (3 downloads / unlimited seeds)")
    }

    // MARK: round-trips

    func testSaveLocationRoundTripsBothCases() {
        let store = PreferencesStore(defaults: defaults)

        // Spaces AND unicode: URL percent-encodes the path; the JSON
        // round-trip must survive it.
        let unicodeFolder = URL(fileURLWithPath: "/Users/tester/My Downloads/☃ torrents ★")
        store.save(AppPreferences(saveLocation: .folder(unicodeFolder)))
        XCTAssertEqual(store.load().saveLocation, .folder(unicodeFolder),
                       "saveLocation .folder did not round-trip through the ephemeral suite")

        store.save(AppPreferences(saveLocation: .askEachTime))
        XCTAssertEqual(store.load().saveLocation, .askEachTime,
                       "saveLocation .askEachTime did not round-trip through the ephemeral suite")
    }

    func testFullPreferencesRoundTripNamesEveryField() {
        // Distinctive non-default value per field — a corrupted or mis-keyed
        // write fails here, and per-key storage makes the failure
        // attributable to one field.
        let store = PreferencesStore(defaults: defaults)
        var original = AppPreferences(
            saveLocation: .folder(URL(fileURLWithPath: "/Users/tester/☃ my downloads")),
            sleepPreventionMode: .downloadingOrSeeding,
            nameFilter: "mörkeys ☃",
            statusFilter: .seeding,
            rowSort: .progress)
        // In-band column widths the store's sanitize pass must leave
        // untouched.
        original.columnWidths = TorrentColumnWidths(
            statusWidth: 137, progressWidth: 158)
        // BOTH queue-limit shapes — numeric downloads AND unlimited seeds —
        // so a write that dropped the sentinel or numericized "unlimited"
        // fails here.
        original.queueLimits = QueueLimits(maxActiveDownloads: 7, maxActiveSeeds: nil)
        store.save(original)

        let loaded = store.load()
        XCTAssertEqual(loaded.saveLocation, original.saveLocation, "saveLocation")
        XCTAssertEqual(loaded.sleepPreventionMode, original.sleepPreventionMode,
                       "sleepPreventionMode")
        XCTAssertEqual(loaded.nameFilter, original.nameFilter, "nameFilter")
        XCTAssertEqual(loaded.statusFilter, original.statusFilter, "statusFilter")
        XCTAssertEqual(loaded.rowSort, original.rowSort, "rowSort")
        XCTAssertEqual(loaded.columnWidths, original.columnWidths,
                       "columnWidths")
        XCTAssertEqual(loaded.queueLimits, original.queueLimits,
                       "queueLimits (numeric downloads + unlimited seeds)")
    }

    func testCorruptKeyDegradesOnlyThatField() {
        // The per-key design's promise: a corrupt value degrades exactly
        // that field to its default; the other fields load normally.
        let store = PreferencesStore(defaults: defaults)
        store.save(AppPreferences(nameFilter: "keep-me", statusFilter: .seeding,
                                  rowSort: .name))
        defaults.set("not-a-valid-raw-value", forKey: "statusFilter")
        defaults.set(Data("garbage-not-json".utf8), forKey: "saveLocation")
        defaults.set("sleep-when-you-feel-like-it", forKey: "sleepPreventionMode")
        // A VALID downloads key (9, must survive) beside a CORRUPT seeds
        // key — 0 is below the sentinel and unreachable from the UI, so it
        // degrades; the two keys degrade independently.
        defaults.set(9, forKey: "queueMaxActiveDownloads")
        defaults.set(0, forKey: "queueMaxActiveSeeds")

        let loaded = store.load()
        XCTAssertEqual(loaded.statusFilter, .all,
                       "a corrupt statusFilter must degrade to the default")
        XCTAssertEqual(loaded.saveLocation, AppPreferences.defaultSaveLocation,
                       "a corrupt saveLocation must degrade to the default")
        XCTAssertEqual(loaded.sleepPreventionMode, .never,
                       "a corrupt sleepPreventionMode must degrade to the default")
        XCTAssertEqual(loaded.nameFilter, "keep-me",
                       "a corrupt key must not affect the other fields")
        XCTAssertEqual(loaded.rowSort, .name,
                       "a corrupt key must not affect the other fields")
        XCTAssertEqual(loaded.queueLimits.maxActiveDownloads, 9,
                       "a VALID queue key must survive the OTHER key's corruption")
        XCTAssertNil(loaded.queueLimits.maxActiveSeeds,
                     "a corrupt seeds value (0) must degrade to the default "
                     + "(unlimited), not to a number")
    }

    // MARK: Queue limits

    func testQueueLimitsUnlimitedSentinelRoundTrips() {
        // nil (unlimited) persists as the -1 sentinel and decodes back to
        // nil — persisting nil as a number, or dropping the sentinel, fails.
        let store = PreferencesStore(defaults: defaults)
        store.save(AppPreferences(queueLimits: QueueLimits(maxActiveDownloads: 3,
                                                           maxActiveSeeds: nil)))
        // The persisted FORM is pinned: -1 is the sentinel, not 0 or an
        // absent key (absent means "first run", which save() never
        // produces).
        XCTAssertEqual(defaults.object(forKey: "queueMaxActiveSeeds") as? Int, -1,
                       "unlimited seeds must persist as the -1 sentinel")
        XCTAssertEqual(defaults.object(forKey: "queueMaxActiveDownloads") as? Int, 3,
                       "a numeric downloads limit persists as itself")
        let loaded = store.load()
        XCTAssertEqual(loaded.queueLimits,
                       QueueLimits(maxActiveDownloads: 3, maxActiveSeeds: nil),
                       "the unlimited sentinel must decode back to nil")

        store.save(AppPreferences(queueLimits: QueueLimits(maxActiveDownloads: nil,
                                                           maxActiveSeeds: nil)))
        let loadedAllUnlimited = store.load()
        XCTAssertNil(loadedAllUnlimited.queueLimits.maxActiveDownloads,
                     "nil downloads must survive as unlimited")
        XCTAssertNil(loadedAllUnlimited.queueLimits.maxActiveSeeds,
                     "nil seeds must survive as unlimited")
    }

    func testQueueLimitPolicySanitizeEdges() {
        XCTAssertEqual(QueueLimitPolicy.sanitized(-1, fallback: 3), nil,
                       "the sentinel is unlimited, never a number")
        XCTAssertEqual(QueueLimitPolicy.sanitized(1, fallback: 3), 1,
                       "the minimum is a legal limit")
        XCTAssertEqual(QueueLimitPolicy.sanitized(500, fallback: 3), 500,
                       "an in-band value survives untouched")
        XCTAssertEqual(QueueLimitPolicy.sanitized(QueueLimitPolicy.maximum, fallback: 3),
                       QueueLimitPolicy.maximum,
                       "the maximum boundary survives")
        XCTAssertEqual(QueueLimitPolicy.sanitized(QueueLimitPolicy.maximum + 1, fallback: 3),
                       QueueLimitPolicy.maximum,
                       "above the band clamps DOWN (the column-widths precedent)")
        XCTAssertEqual(QueueLimitPolicy.sanitized(0, fallback: 3), 3,
                       "0 is corrupt (unreachable from the UI) — degrade to default")
        XCTAssertEqual(QueueLimitPolicy.sanitized(-2, fallback: 3), 3,
                       "below the sentinel is corrupt — degrade to default")
        // A corrupt value degrades to the field's default even when that
        // default IS unlimited.
        XCTAssertNil(QueueLimitPolicy.sanitized(0, fallback: nil),
                     "corrupt value + unlimited default degrades to unlimited")
        XCTAssertEqual(QueueLimitPolicy.persisted(nil), -1,
                       "nil persists as the sentinel")
        XCTAssertEqual(QueueLimitPolicy.persisted(7), 7,
                       "a number persists as itself")
    }

    @MainActor
    func testQueueLimitsModelMutationPreservesOtherHolders() {
        // Merge-on-write: this mutation changes ITS field only and
        // preserves the toolbar's and list view's fields from the store's
        // current state.
        let store = PreferencesStore(defaults: defaults)
        var merged = store.load()
        merged.nameFilter = "toolbar-mine"
        merged.columnWidths = TorrentColumnWidths(statusWidth: 111, progressWidth: 222)
        store.save(merged)

        let model = PreferencesModel(preferences: store.load(), store: store)
        model.update(queueLimits: QueueLimits(maxActiveDownloads: 5, maxActiveSeeds: 2))

        let after = store.load()
        XCTAssertEqual(after.queueLimits,
                       QueueLimits(maxActiveDownloads: 5, maxActiveSeeds: 2),
                       "the window's queueLimits mutation must persist")
        XCTAssertEqual(after.nameFilter, "toolbar-mine",
                       "the queueLimits mutation must NOT clobber the toolbar's field")
        XCTAssertEqual(after.columnWidths,
                       TorrentColumnWidths(statusWidth: 111, progressWidth: 222),
                       "the queueLimits mutation must NOT clobber the list view's fields")
        XCTAssertEqual(model.preferences.queueLimits.maxActiveDownloads, 5,
                       "the model's published copy must track the write")
    }

    // MARK: Sort labels

    func testRowSortMenuLabelsAreTheExplanatorySet() {
        // String-for-string pins of what the dropdown says — any label
        // drift (back to "Add order", or a rewording) fails.
        XCTAssertEqual(RowSort.none.menuLabel, "Added Order",
                       ".none must be labeled 'Added Order' (the explanatory rename)")
        XCTAssertEqual(RowSort.name.menuLabel, "Name", ".name label drifted")
        XCTAssertEqual(RowSort.progress.menuLabel, "Progress", ".progress label drifted")
        XCTAssertEqual(RowSort.state.menuLabel, "State", ".state label drifted")
    }

    func testRowSortRawValueIsStableAcrossTheLabelRename() {
        // The label-only rename must leave the persisted format untouched:
        // a pre-rename install's stored "none" decodes to .none with no
        // migration. (If the rawValue ever changed, the LOAD-side assert
        // would still pass via the default — the WRITE-side assert is the
        // load-bearing half.)
        let store = PreferencesStore(defaults: defaults)

        defaults.set("none", forKey: "rowSort")
        XCTAssertEqual(store.load().rowSort, .none,
                       "the persisted rawValue 'none' must decode to .none (no migration)")

        store.save(AppPreferences(rowSort: .none))
        XCTAssertEqual(defaults.string(forKey: "rowSort"), "none",
                       "saving .none must persist the rawValue 'none'")
    }

    // MARK: flush durability

    func testFlushDurability() {
        let store = PreferencesStore(defaults: defaults)
        let saved = AppPreferences(
            saveLocation: .askEachTime,
            nameFilter: "durable-marker",
            statusFilter: .queued,
            rowSort: .state)
        store.save(saved)
        store.flush()

        // NOT mutation-sensitive — see the file header for the measured
        // verdict. This pins the cross-instance read path over a saved
        // suite.
        let reader = PreferencesStore(defaults: UserDefaults(suiteName: suiteName)!)
        XCTAssertEqual(reader.load(), saved,
                       "a second store instance over the same suite did not see the saved preferences")
    }

    // MARK: observable model

    @MainActor
    func testPreferencesModelUpdatePublishesAndPersists() {
        let store = PreferencesStore(defaults: defaults)
        let model = PreferencesModel(preferences: AppPreferences(), store: store)
        XCTAssertEqual(model.preferences, AppPreferences(),
                       "the model must start from the passed preferences")

        let updated = AppPreferences(
            saveLocation: .askEachTime,
            nameFilter: "mörkeys",
            statusFilter: .seeding,
            rowSort: .name)
        model.update(updated)

        XCTAssertEqual(model.preferences, updated, "update(_:) did not publish")
        // ... AND persisted immediately — a fresh store over the same suite
        // sees it (the daemon holds the value; no flush needed
        // in-process).
        let reader = PreferencesStore(defaults: UserDefaults(suiteName: suiteName)!)
        XCTAssertEqual(reader.load(), updated, "update(_:) did not persist")
    }

    // MARK: status filter mapping

    func testStatusFilterBucketMapping() {
        let allStates: [TorrentState] = [
            .paused, .stopped, .checking, .checkingResumeData,
            .fetchingMetadata, .queued, .downloading, .seeding,
            .allocating, .moving,
        ]
        XCTAssertEqual(allStates.count, 10,
                       "the table must cover every TorrentState case")
        for state in allStates {
            XCTAssertTrue(TorrentStatusFilter.all.matches(state),
                          ".all must match \(state)")
        }
        XCTAssertTrue(TorrentStatusFilter.all.matches(nil),
                      ".all must match a nil state")

        // .active rides on isActive: allocating/moving included (no bucket
        // of their own); paused/queued/stopped/nil excluded — stopped is
        // deliberately NOT in isActive.
        for state in [TorrentState.checking, .checkingResumeData, .fetchingMetadata,
                      .downloading, .seeding, .allocating, .moving] {
            XCTAssertTrue(TorrentStatusFilter.active.matches(state),
                          ".active must match \(state)")
        }
        XCTAssertFalse(TorrentStatusFilter.active.matches(.paused),
                       ".active must not match .paused")
        XCTAssertFalse(TorrentStatusFilter.active.matches(.queued),
                       ".active must not match .queued")
        XCTAssertFalse(TorrentStatusFilter.active.matches(.stopped),
                       ".active must not match .stopped (2026-12-27 fix: "
                       + "stopped is not isActive)")
        XCTAssertFalse(TorrentStatusFilter.active.matches(nil),
                       ".active must not match a nil state")

        XCTAssertTrue(TorrentStatusFilter.downloading.matches(.downloading))
        XCTAssertFalse(TorrentStatusFilter.downloading.matches(.seeding))
        XCTAssertTrue(TorrentStatusFilter.seeding.matches(.seeding))
        XCTAssertFalse(TorrentStatusFilter.seeding.matches(.downloading))
        XCTAssertTrue(TorrentStatusFilter.paused.matches(.paused))
        XCTAssertFalse(TorrentStatusFilter.paused.matches(.queued))
        XCTAssertTrue(TorrentStatusFilter.queued.matches(.queued))
        XCTAssertFalse(TorrentStatusFilter.queued.matches(.paused))
        // .stopped is its own bucket — the only place stopped torrents
        // surface besides .all.
        XCTAssertTrue(TorrentStatusFilter.stopped.matches(.stopped))
        XCTAssertFalse(TorrentStatusFilter.stopped.matches(.paused))
        XCTAssertFalse(TorrentStatusFilter.stopped.matches(.queued))

        XCTAssertTrue(TorrentStatusFilter.checking.matches(.checking))
        XCTAssertTrue(TorrentStatusFilter.checking.matches(.checkingResumeData))
        XCTAssertFalse(TorrentStatusFilter.checking.matches(.fetchingMetadata))

        XCTAssertTrue(TorrentStatusFilter.fetchingMetadata.matches(.fetchingMetadata))
        XCTAssertFalse(TorrentStatusFilter.fetchingMetadata.matches(.checking))

        // nil matches ONLY .all — a just-added row (no status observed yet)
        // vanishes from every non-All filter until the first refresh.
        // Documented behavior, not a bug.
        for filter in [TorrentStatusFilter.active, .downloading, .seeding, .paused,
                       .queued, .stopped, .checking, .fetchingMetadata] {
            XCTAssertFalse(filter.matches(nil),
                           "\(filter) must not match a nil state")
        }

        // The enum is additive — an old stored filter value decodes exactly
        // as before.
        XCTAssertEqual(TorrentStatusFilter.stopped.rawValue, "stopped")
        XCTAssertEqual(TorrentStatusFilter(rawValue: "stopped"), .stopped)
        XCTAssertEqual(TorrentStatusFilter(rawValue: "paused"), .paused)
        XCTAssertEqual(TorrentStatusFilter(rawValue: "queued"), .queued)
    }
}