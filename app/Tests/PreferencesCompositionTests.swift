import XCTest
@testable import LittleTorrent

// The pure-logic pieces plus two pins:
//
//  - `SaveLocation.resolvedDefaultSavePath()` — the no-panel add path's
//    resolution (folder -> its URL; ask-each-time -> the Downloads-or-home
//    fallback).
//  - Single-source-of-truth: the preferences window and the list toolbar
//    both write the SAME per-key store; a change through one holder must
//    never clobber the other's change, in either order. The mutation that
//    clobbers (a whole-seeded-copy write path) fails
//    testWindowAndToolbarChangesNeverClobberEachOther by name.
//  - Test-path guard: the hosted test run launches the real app, so the
//    GUI bootstrap runs inside the test process — the single-instance
//    holder must NEVER be built against `.standard` during tests.
//
// F12 discipline: every UserDefaults touch is an ephemeral
// `UserDefaults(suiteName:)` suite — never `.standard`. Cleanup: fresh
// UUID name, domain removed, on-disk plist removed after a short settle
// (the daemon may recreate an EMPTY plist after cleanup — inert,
// UUID/test-named, never the app's real domain).

final class PreferencesCompositionTests: XCTestCase {

    private let savePath = URL(fileURLWithPath: "/tmp/lt-xctest-preferences")

    // MARK: resolvedDefaultSavePath (pure)

    func testResolvedDefaultSavePathFolderCase() {
        // The fixture's spaces AND unicode must survive verbatim — no
        // normalization.
        let url = URL(fileURLWithPath: "/Users/tester/My Downloads/☃ torrents ★")
        XCTAssertEqual(SaveLocation.folder(url).resolvedDefaultSavePath(), url,
                       ".folder must resolve to its own URL")
    }

    func testResolvedDefaultSavePathAskEachTimeFallsBackToDownloadsOrHome() {
        // The panel-less add path — the GUI's ask flow goes through the
        // panel + explicit override instead. Same expression the
        // AppPreferences default uses.
        let resolved = SaveLocation.askEachTime.resolvedDefaultSavePath()
        XCTAssertEqual(
            resolved,
            AppEnvironment.resolveDownloadsDirectory()
                ?? FileManager.default.homeDirectoryForCurrentUser,
            "ask-each-time must resolve to the Downloads-or-home no-panel fallback")
        let home = FileManager.default.homeDirectoryForCurrentUser
        XCTAssertTrue(resolved.path.hasPrefix(home.path),
                      "the fallback \(resolved.path) is not under the home directory")
    }

    // MARK: Single-source-of-truth pin

    @MainActor
    func testWindowAndToolbarChangesNeverClobberEachOther() {
        // Both holders seed from the SAME store load — the store is the
        // source of truth, the two in-memory copies are converged views.
        let suiteName = "com.littorrent.tests.ssot-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)
        // A nil suite means the daemon rejected the name — fail loudly
        // rather than skip silently.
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

        model.update(saveLocation: .folder(folderA))
        XCTAssertEqual(store.load().saveLocation, .folder(folderA),
                       "the window's update must persist saveLocation")

        // 🔴 The clobber this pin targets: a write path that saved the
        //    view model's whole SEEDED copy would let its stale
        //    saveLocation clobber the window's change back.
        vm.setNameFilter("mine")
        vm.setStatusFilter(.seeding)
        let afterToolbar = store.load()
        XCTAssertEqual(afterToolbar.nameFilter, "mine",
                       "setNameFilter must write through")
        XCTAssertEqual(afterToolbar.statusFilter, .seeding,
                       "setStatusFilter must write through")
        XCTAssertEqual(afterToolbar.saveLocation, .folder(folderA),
                       "the toolbar's write-through must NOT clobber the window's saveLocation change")

        // The window's update merges against the store's CURRENT state,
        // never its own possibly-stale copy.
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

        // The window's published copy tracks the store — the save-path
        // provider reads it at add time, so it must never go stale.
        XCTAssertEqual(model.preferences.saveLocation, .askEachTime)
        XCTAssertEqual(model.preferences.nameFilter, "mine")
    }

    // MARK: test-path guard pin (F12)

    @MainActor
    func testPreferencesHolderIsGuardedForTheTestPath() {
        // LT_SELFTEST isn't set here, so the XCTest-bundle-injection
        // branch is what catches this hosted run.
        XCTAssertTrue(PreferencesHolder.isTestPath,
                      "the test-path guard must detect the hosted XCTest run")
        // A marker written via a fresh instance over the holder's suite
        // name must be visible through the holder's store — a
        // `.standard`-backed holder could not see it.
        let marker = "holder-guard-marker-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: PreferencesHolder.testSuiteName)
        XCTAssertNotNil(suite,
                        "the holder's ephemeral suite could not be created")
        suite?.set(marker, forKey: "nameFilter")
        XCTAssertEqual(PreferencesHolder.shared?.store.load().nameFilter, marker,
                       "the holder must read the ephemeral suite — a .standard-backed holder would not see this marker")
        // Cleanup: domain + on-disk plist. The holder's static stays
        // materialized for the process lifetime — no later test uses it.
        suite?.removePersistentDomain(forName: PreferencesHolder.testSuiteName)
        Thread.sleep(forTimeInterval: 0.15)
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(PreferencesHolder.testSuiteName).plist")
        try? FileManager.default.removeItem(at: plist)
    }
}