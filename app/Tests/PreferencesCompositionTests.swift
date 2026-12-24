import XCTest
@testable import LittleTorrent

// 5d XCTest surface (breakdown-5.md §5d): the piece's pure-logic additions
// and the two pins the step depends on.
//
//  - `SaveLocation.resolvedDefaultSavePath()` — the no-panel add path's
//    resolution (folder → its URL; ask-each-time → the F9 Downloads-or-
//    home fallback). Pure logic; the XCTest surface per the spec.
//  - The SINGLE-SOURCE-OF-TRUTH pin: the preferences window (model's
//    owned-field `update(saveLocation:)`) and the list toolbar (the view
//    model's merge-on-write setters) both write the SAME per-key store;
//    `testWindowAndToolbarChangesNeverClobberEachOther` proves a change
//    through one holder NEVER clobbers the other's change — in either
//    order. The mutation that clobbers (the pre-5d whole-seeded-copy
//    write path) FAILS this test by name.
//  - The TEST-PATH GUARD pin: the hosted test run launches the real app
//    (F12/B7), so the GUI bootstrap runs inside the test process — the
//    single-instance holder must NEVER be built against `.standard`
//    during tests. `testPreferencesHolderIsGuardedForTheTestPath` pins
//    the detection (it fires in the hosted run) and that the holder reads
//    the EPHEMERAL suite.
//
// F12 discipline: every UserDefaults touch is an ephemeral
// `UserDefaults(suiteName:)` suite — never `.standard`. Suite lifecycle
// follows 5a's pattern: fresh UUID name, domain removed, on-disk plist
// removed after a short settle (the daemon may recreate an EMPTY plist
// after cleanup — inert, UUID/test-named, never the app's real domain).

final class PreferencesCompositionTests: XCTestCase {

    private let savePath = URL(fileURLWithPath: "/tmp/lt-xctest-preferences")

    // MARK: resolvedDefaultSavePath (pure)

    func testResolvedDefaultSavePathFolderCase() {
        // Spaces AND unicode (the 5a round-trip's shape): the folder case
        // resolves to its own URL, verbatim.
        let url = URL(fileURLWithPath: "/Users/tester/My Downloads/☃ torrents ★")
        XCTAssertEqual(SaveLocation.folder(url).resolvedDefaultSavePath(), url,
                       ".folder must resolve to its own URL")
    }

    func testResolvedDefaultSavePathAskEachTimeFallsBackToDownloadsOrHome() {
        // The F9 pattern, exactly — the same expression the AppPreferences
        // default uses (Downloads via AppEnvironment, nil-safe home-dir
        // fallback). This is the AE/panel-less add path's resolution
        // (resolution 3); the GUI's ask flow goes through the panel +
        // explicit override instead (5c's guiSaveFolder).
        let resolved = SaveLocation.askEachTime.resolvedDefaultSavePath()
        XCTAssertEqual(
            resolved,
            AppEnvironment.resolveDownloadsDirectory()
                ?? FileManager.default.homeDirectoryForCurrentUser,
            "ask-each-time must resolve to the Downloads-or-home no-panel fallback")
        // Semantic sanity: under the user's home directory.
        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertTrue(resolved.path.hasPrefix(home.path),
                      "the fallback \(resolved.path) is not under the home directory")
    }

    // MARK: single-source-of-truth pin (the 5d design question)

    @MainActor
    func testWindowAndToolbarChangesNeverClobberEachOther() {
        // Setup mirrors the bootstrap's wiring (F5): BOTH holders seed
        // from the SAME store load — the store is the source of truth,
        // the two in-memory copies are converged views.
        let suiteName = "com.littorrent.tests.ssot-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)
        // A nil suite means the daemon rejected the name — fail loudly
        // rather than skip silently (house discipline, 5a's pattern).
        XCTAssertNotNil(defaults, "ephemeral suite \(suiteName) could not be created")
        defer {
            defaults?.removePersistentDomain(forName: suiteName)
            Thread.sleep(forTimeInterval: 0.15)
            let plist = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suiteName).plist")
            try? FileManager.default.removeItem(at: plist)
        }
        let store = PreferencesStore(defaults: defaults!)
        let loaded = store.load() // all defaults — a fresh install
        let model = PreferencesModel(preferences: loaded, store: store)
        let vm = TorrentListViewModel(
            engine: FakeEngine(),
            savePathProvider: { self.savePath },
            preferences: loaded,
            preferencesStore: store)

        let folderA = URL(fileURLWithPath: "/tmp/ssot-folder-a")

        // 1. The preferences window changes saveLocation (its owned
        //    field) — the owned-field mutation persists it.
        model.update(saveLocation: .folder(folderA))
        XCTAssertEqual(store.load().saveLocation, .folder(folderA),
                       "the window's update must persist saveLocation")

        // 2. The toolbar changes filters AFTER the window's change. The
        //    merge-on-write must preserve the window's NEW saveLocation.
        //    🔴 This is the clobber the pinning mutation targets: the
        //    pre-5d write path saved the view model's whole SEEDED copy —
        //    its stale saveLocation clobbered the window's change back.
        vm.setNameFilter("mine")
        vm.setStatusFilter(.seeding)
        let afterToolbar = store.load()
        XCTAssertEqual(afterToolbar.nameFilter, "mine",
                       "setNameFilter must write through")
        XCTAssertEqual(afterToolbar.statusFilter, .seeding,
                       "setStatusFilter must write through")
        XCTAssertEqual(afterToolbar.saveLocation, .folder(folderA),
                       "the toolbar's write-through must NOT clobber the window's saveLocation change")

        // 3. The window changes saveLocation AGAIN — it must preserve the
        //    toolbar's filter changes (its update merges against the
        //    store's current state, never its own possibly-stale copy).
        model.update(saveLocation: .askEachTime)
        let afterWindow = store.load()
        XCTAssertEqual(afterWindow.saveLocation, .askEachTime,
                       "the window's second update must persist")
        XCTAssertEqual(afterWindow.nameFilter, "mine",
                       "the window's update must NOT clobber the toolbar's filter change")
        XCTAssertEqual(afterWindow.statusFilter, .seeding,
                       "the window's update must NOT clobber the toolbar's filter change")
        XCTAssertEqual(afterWindow.rowSort, .none,
                       "untouched fields keep their values")

        // The window's published copy tracks the store (converged view —
        // the save-path provider reads it at add time, so it must never
        // serve a stale saveLocation).
        XCTAssertEqual(model.preferences.saveLocation, .askEachTime)
        XCTAssertEqual(model.preferences.nameFilter, "mine")
    }

    // MARK: test-path guard pin (F12)

    @MainActor
    func testPreferencesHolderIsGuardedForTheTestPath() {
        // F12: the hosted test run launches the REAL app (B7), so the GUI
        // bootstrap runs inside the test process — the holder must NEVER
        // be built against `.standard` during tests.
        // 1. The detection fires on this (hosted) run: LT_SELFTEST is not
        //    set here, so the XCTest-bundle-injection branch is what
        //    catches this path — pinning it empirically (the idiom's
        //    behavior in THIS hosted setup is verified here, not assumed).
        XCTAssertTrue(PreferencesHolder.isTestPath,
                      "the test-path guard must detect the hosted XCTest run")
        // 2. The holder reads the EPHEMERAL suite, not `.standard`: a
        //    marker written via a fresh instance over the holder's suite
        //    name is visible through the holder's store. A
        //    `.standard`-backed holder could not see it (nothing ever
        //    writes those keys to the real domain — 5d's done-criterion
        //    plist check verifies the real domain stays untouched).
        let marker = "holder-guard-marker-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: PreferencesHolder.testSuiteName)
        XCTAssertNotNil(suite,
                        "the holder's ephemeral suite could not be created")
        suite?.set(marker, forKey: "nameFilter")
        XCTAssertEqual(PreferencesHolder.shared?.store.load().nameFilter, marker,
                       "the holder must read the ephemeral suite — a .standard-backed holder would not see this marker")
        // Cleanup (5a's discipline): domain + on-disk plist. The holder's
        // static stays materialized for the process lifetime (its store
        // now reads defaults again) — no later test uses it.
        suite?.removePersistentDomain(forName: PreferencesHolder.testSuiteName)
        Thread.sleep(forTimeInterval: 0.15)
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(PreferencesHolder.testSuiteName).plist")
        try? FileManager.default.removeItem(at: plist)
    }
}