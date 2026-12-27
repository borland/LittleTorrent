import XCTest
@testable import LittleTorrent

// 5a XCTest surface (breakdown-5.md §5a / resolution 6): the preferences
// model + persistence are PURE logic — ephemeral UserDefaults suites only
// (F12: the hosted test run launches the real app; `.standard` writes
// would pollute the real preferences domain and make tests
// order-dependent). Every suite is a fresh UUID name, created in setUp
// and fully removed in tearDown — domain AND the on-disk plist (verified
// empirically 2026-12-24: `removePersistentDomain` alone leaves the file
// behind, so tearDown removes it explicitly; nothing accumulates in
// ~/Library/Preferences).
//
// Durability note (the 5a mutation-prove requirement) — the honest
// verdict, measured 2026-12-24: the spec's durability check ("a second
// store instance over the same suite sees the saved value") is NOT
// mutation-sensitive on its own — UserDefaults instances share the
// daemon's state, so it passes even with flush() dropped. The
// on-disk-plist alternative was built, measured, and REJECTED:
// cfprefsd's disk writes for a suite are phase-dependent and
// non-deterministic — the identical write+flush sequence landed all
// keys at 1.83 s, 6.17 s, and never within 12 s across runs — and
// synchronize() does not accelerate them (no-sync landed at 9.80 s ≈
// the sync variants' ~9.85 s; Apple's own docs call synchronize()
// "unnecessary and shouldn't be used"). No honest, non-flaky in-process
// check can distinguish "flush() called" from "flush() dropped" on this
// host, so the 5a mutation is reported as NOT caught rather than
// papered over with a vacuous disk check. `testFlushDurability` pins
// what IS provable: the store's cross-instance read path over a saved
// suite.

final class AppPreferencesTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.littorrent.tests.app-prefs-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        // A nil suite means the daemon rejected the name — fail loudly
        // rather than skip silently (house discipline).
        XCTAssertNotNil(defaults, "ephemeral suite \(suiteName ?? "<nil>") could not be created")
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        // Remove the domain, give any in-flight daemon write a moment,
        // then remove the on-disk plist (removePersistentDomain alone
        // leaves it — probe 2026-12-24). Known residue: in the hosted
        // run the daemon may recreate an EMPTY plist after this cleanup
        // (observed 2026-12-24) — inert, UUID-named, and never the app's
        // real domain (F12 holds). UUID names make leftovers harmless,
        // but the F12 hygiene rule says remove what can be removed.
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
        // Fresh suite: no keys at all — load() must yield the documented
        // defaults, field by field.
        let store = PreferencesStore(defaults: defaults)
        let loaded = store.load()

        // The F9 default: Downloads via resolveDownloadsDirectory(), with
        // the bootstrap's nil-safe home-dir fallback. Pinning the exact
        // expression catches a default that drifts to another folder.
        XCTAssertEqual(
            loaded.saveLocation,
            .folder(AppEnvironment.resolveDownloadsDirectory()
                ?? FileManager.default.homeDirectoryForCurrentUser),
            "default saveLocation is not the F9 Downloads-or-home pattern")
        // Semantic sanity: the default is under the user's home directory.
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
        // Sleep prevention (enhancement, 2026-12-27): the default is
        // `.never` — a power-management behavior change is opt-in.
        XCTAssertEqual(loaded.sleepPreventionMode, .never,
                       "default sleepPreventionMode must be .never (opt-in)")
        // Queue limits (2026-12-27 enhancement): a fresh install (no keys)
        // decodes to the DOCUMENTED defaults — 3 downloads / unlimited
        // seeds. This pin IS the single-defaults-place discipline: the
        // values live in exactly one place (AppPreferences.queueLimits'
        // field default), and an old preferences blob without the keys
        // must land on them, never degrade. A later user correction of
        // the defaults reading changes the field default and this pin
        // together — one line + one expectation.
        XCTAssertEqual(loaded.queueLimits,
                       QueueLimits(maxActiveDownloads: 3, maxActiveSeeds: nil),
                       "an old blob without the queue-limit keys must decode "
                       + "to the documented defaults (3 downloads / unlimited seeds)")
    }

    // MARK: round-trips

    func testSaveLocationRoundTripsBothCases() {
        let store = PreferencesStore(defaults: defaults)

        // Spaces AND unicode: URL(fileURLWithPath:) percent-encodes the
        // path; the JSON round-trip must survive it (probe 2026-12-24:
        // URL Codable round-trips equal for such paths).
        let unicodeFolder = URL(fileURLWithPath: "/Users/tester/My Downloads/☃ torrents ★")
        store.save(AppPreferences(saveLocation: .folder(unicodeFolder)))
        XCTAssertEqual(store.load().saveLocation, .folder(unicodeFolder),
                       "saveLocation .folder did not round-trip through the ephemeral suite")

        store.save(AppPreferences(saveLocation: .askEachTime))
        XCTAssertEqual(store.load().saveLocation, .askEachTime,
                       "saveLocation .askEachTime did not round-trip through the ephemeral suite")
    }

    func testFullPreferencesRoundTripNamesEveryField() {
        // Distinctive non-default value per field: a corrupted, dropped,
        // or mis-keyed write fails HERE and the message names the field
        // (the 5a mutation-prove requirement — per-key storage makes the
        // failure attributable to one field).
        let store = PreferencesStore(defaults: defaults)
        var original = AppPreferences(
            saveLocation: .folder(URL(fileURLWithPath: "/Users/tester/☃ my downloads")),
            // Sleep prevention (enhancement, 2026-12-27) joins the
            // every-field sweep: a distinctive non-default mode.
            sleepPreventionMode: .downloadingOrSeeding,
            nameFilter: "mörkeys ☃",
            statusFilter: .seeding,
            rowSort: .progress)
        // The resizable list columns (UI bug fix, 2026-12-27) join the
        // every-field sweep: in-band, distinctive values that the
        // store's sanitize pass leaves untouched.
        original.columnWidths = TorrentColumnWidths(
            statusWidth: 137, progressWidth: 158)
        // Queue limits (2026-12-27 enhancement) join the sweep: BOTH
        // shapes — a numeric downloads limit AND unlimited seeds — so a
        // write that dropped the sentinel or substituted a number for
        // "unlimited" fails here.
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
        // Sleep prevention (enhancement, 2026-12-27) joins the per-field
        // degrade sweep: a corrupt mode raw value.
        defaults.set("sleep-when-you-feel-like-it", forKey: "sleepPreventionMode")
        // Queue limits (2026-12-27 enhancement) join the sweep: a VALID
        // downloads key (9 — must survive) beside a CORRUPT seeds key (0 —
        // below the sentinel's -1 and unreachable from the UI's 1...max
        // band, so it degrades to the default), proving the two keys
        // degrade independently.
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

    // MARK: queue limits (2026-12-27 queue-management enhancement)

    func testQueueLimitsUnlimitedSentinelRoundTrips() {
        // The unlimited representation, end to end through the store:
        // nil (the model's unlimited) persists as the -1 sentinel and
        // decodes back to nil — both members, both directions. A design
        // that persisted nil as a number (or dropped the sentinel) fails.
        let store = PreferencesStore(defaults: defaults)
        store.save(AppPreferences(queueLimits: QueueLimits(maxActiveDownloads: 3,
                                                           maxActiveSeeds: nil)))
        // The persisted FORM is pinned too: -1 is the sentinel, not 0 or
        // an absent key (an absent key would mean "first run", which
        // save() never produces).
        XCTAssertEqual(defaults.object(forKey: "queueMaxActiveSeeds") as? Int, -1,
                       "unlimited seeds must persist as the -1 sentinel")
        XCTAssertEqual(defaults.object(forKey: "queueMaxActiveDownloads") as? Int, 3,
                       "a numeric downloads limit persists as itself")
        let loaded = store.load()
        XCTAssertEqual(loaded.queueLimits,
                       QueueLimits(maxActiveDownloads: 3, maxActiveSeeds: nil),
                       "the unlimited sentinel must decode back to nil")

        // BOTH unlimited: the sentinel on both keys.
        store.save(AppPreferences(queueLimits: QueueLimits(maxActiveDownloads: nil,
                                                           maxActiveSeeds: nil)))
        let loadedAllUnlimited = store.load()
        XCTAssertNil(loadedAllUnlimited.queueLimits.maxActiveDownloads,
                     "nil downloads must survive as unlimited")
        XCTAssertNil(loadedAllUnlimited.queueLimits.maxActiveSeeds,
                     "nil seeds must survive as unlimited")
    }

    func testQueueLimitPolicySanitizeEdges() {
        // The documented sanitize/clamp rules (QueueLimitPolicy's type
        // doc), edge by edge:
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
        // The unlimited fallback shape: a corrupt value degrades to the
        // field's default even when that default IS unlimited.
        XCTAssertNil(QueueLimitPolicy.sanitized(0, fallback: nil),
                     "corrupt value + unlimited default degrades to unlimited")
        // persisted(): the inverse mapping.
        XCTAssertEqual(QueueLimitPolicy.persisted(nil), -1,
                       "nil persists as the sentinel")
        XCTAssertEqual(QueueLimitPolicy.persisted(7), 7,
                       "a number persists as itself")
    }

    @MainActor
    func testQueueLimitsModelMutationPreservesOtherHolders() {
        // The window's queueLimits mutation is merge-on-write: it changes
        // ITS field only and preserves the toolbar's and list view's
        // fields from the store's current state (the same contract
        // testWindowAndToolbarChangesNeverClobberEachOther pins for
        // saveLocation).
        let store = PreferencesStore(defaults: defaults)
        // The toolbar/list-view holder's state, written first.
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

    // MARK: sort labels (the "Add Order" rename)

    func testRowSortMenuLabelsAreTheExplanatorySet() {
        // The improvements requirement: the sort dropdown's `.none` entry
        // was labeled "Add order" and read like a no-op. It is renamed to
        // "Added Order" (the mode keeps rows in add order). The picker
        // renders RowSort.menuLabel for every entry, so pinning the four
        // strings here pins what the dropdown says — string-for-string,
        // so ANY label drift (back to "Add order", or a rewording) fails.
        XCTAssertEqual(RowSort.none.menuLabel, "Added Order",
                       ".none must be labeled 'Added Order' (the explanatory rename)")
        XCTAssertEqual(RowSort.name.menuLabel, "Name", ".name label drifted")
        XCTAssertEqual(RowSort.progress.menuLabel, "Progress", ".progress label drifted")
        XCTAssertEqual(RowSort.state.menuLabel, "State", ".state label drifted")
    }

    func testRowSortRawValueIsStableAcrossTheLabelRename() {
        // The rename changed the LABEL only — the persisted format must be
        // untouched: a pre-rename install's stored "none" has to decode to
        // `.none` with no migration and no degrade-to-default, and the
        // write side must keep emitting "none". (If the rawValue ever
        // changes, the LOAD-side assert still passes via the default — the
        // renamed case IS the default — so the WRITE-side rawValue assert
        // is the load-bearing half.)
        let store = PreferencesStore(defaults: defaults)

        // Simulate the pre-rename persisted value verbatim.
        defaults.set("none", forKey: "rowSort")
        XCTAssertEqual(store.load().rowSort, .none,
                       "the persisted rawValue 'none' must decode to .none (no migration)")

        // The write side must keep emitting the same rawValue.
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

        // The spec-mandated durability check: a second store instance over
        // the same suite sees the saved value. HONEST LIMITATION (probes
        // 2026-12-24, full record in the file header): this check is NOT
        // mutation-sensitive — instances share the daemon's state, so it
        // passes even with flush() dropped, and the on-disk-plist
        // alternative was measured non-deterministic (phase-dependent
        // landing 1.83 s to never-within-12 s; synchronize() does not
        // accelerate it). The 5a mutation "drop the flush() write" is
        // therefore reported as NOT caught by any honest in-process check
        // on this host; flush() stands as step 6's documented contract,
        // and this test pins what IS provable: the store's cross-instance
        // read path over a saved suite.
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

        // Published ...
        XCTAssertEqual(model.preferences, updated, "update(_:) did not publish")
        // ... AND persisted immediately: a fresh store over the same
        // suite sees it (no flush needed for the in-process read — the
        // daemon holds the value; see the file header for the durability
        // verdict).
        let reader = PreferencesStore(defaults: UserDefaults(suiteName: suiteName)!)
        XCTAssertEqual(reader.load(), updated, "update(_:) did not persist")
    }

    // MARK: status filter mapping

    func testStatusFilterBucketMapping() {
        // .all matches every state AND nil (F4). The list carries all TEN
        // states since the 2026-12-27 pause/stop fix added .stopped.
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

        // .active rides on isActive: allocating/moving included (they have
        // no bucket of their own); paused/queued/STOPPED/nil excluded —
        // stopped is deliberately NOT in isActive (2026-12-27 pause/stop
        // fix), so it never rides .active.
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

        // The single-state buckets.
        XCTAssertTrue(TorrentStatusFilter.downloading.matches(.downloading))
        XCTAssertFalse(TorrentStatusFilter.downloading.matches(.seeding))
        XCTAssertTrue(TorrentStatusFilter.seeding.matches(.seeding))
        XCTAssertFalse(TorrentStatusFilter.seeding.matches(.downloading))
        XCTAssertTrue(TorrentStatusFilter.paused.matches(.paused))
        XCTAssertFalse(TorrentStatusFilter.paused.matches(.queued))
        XCTAssertTrue(TorrentStatusFilter.queued.matches(.queued))
        XCTAssertFalse(TorrentStatusFilter.queued.matches(.paused))
        // The 2026-12-27 addition: .stopped is its own bucket — the only
        // place stopped torrents surface besides .all.
        XCTAssertTrue(TorrentStatusFilter.stopped.matches(.stopped))
        XCTAssertFalse(TorrentStatusFilter.stopped.matches(.paused))
        XCTAssertFalse(TorrentStatusFilter.stopped.matches(.queued))

        // .checking covers .checking AND .checkingResumeData (spec-named).
        XCTAssertTrue(TorrentStatusFilter.checking.matches(.checking))
        XCTAssertTrue(TorrentStatusFilter.checking.matches(.checkingResumeData))
        XCTAssertFalse(TorrentStatusFilter.checking.matches(.fetchingMetadata))

        XCTAssertTrue(TorrentStatusFilter.fetchingMetadata.matches(.fetchingMetadata))
        XCTAssertFalse(TorrentStatusFilter.fetchingMetadata.matches(.checking))

        // The nil-state rule (F4/F3): nil matches ONLY .all — a just-added
        // row (no status observed yet) vanishes from every non-All filter
        // until the first refresh. Documented behavior, not a bug.
        for filter in [TorrentStatusFilter.active, .downloading, .seeding, .paused,
                       .queued, .stopped, .checking, .fetchingMetadata] {
            XCTAssertFalse(filter.matches(nil),
                           "\(filter) must not match a nil state")
        }

        // The raw value is stable and additive: "stopped" decodes, and the
        // pre-fix raw values are untouched (the enum is additive — an old
        // stored filter value decodes exactly as before).
        XCTAssertEqual(TorrentStatusFilter.stopped.rawValue, "stopped")
        XCTAssertEqual(TorrentStatusFilter(rawValue: "stopped"), .stopped)
        XCTAssertEqual(TorrentStatusFilter(rawValue: "paused"), .paused)
        XCTAssertEqual(TorrentStatusFilter(rawValue: "queued"), .queued)
    }
}