import XCTest
@testable import LittleTorrent

// Pins the single-source-of-truth property: the preferences window and
// toolbar write the SAME per-key store, and neither may clobber the other's
// change. All UserDefaults touches use ephemeral suiteName suites — the
// hosted run launches the real app and .standard would pollute it.

final class PreferencesCompositionTests: XCTestCase {

    private let savePath = URL(fileURLWithPath: "/tmp/lt-xctest-preferences")

    // MARK: resolvedDefaultSavePath

    func testResolvedDefaultSavePathFolderCase() {
        // Spaces and unicode in the fixture must survive verbatim.
        let url = URL(fileURLWithPath: "/Users/tester/My Downloads/☃ torrents ★")
        XCTAssertEqual(SaveLocation.folder(url).resolvedDefaultSavePath(), url,
                       ".folder must resolve to its own URL")
    }

    func testResolvedDefaultSavePathAskEachTimeFallsBackToDownloadsOrHome() {
        // The panel-less add path; the GUI's ask flow uses the panel plus
        // an explicit override.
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
        // Both holders seed from the same store load; the store is the
        // source of truth.
        let suiteName = "com.littorrent.tests.ssot-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)
        // Fail loudly if the daemon rejected the suite name.
        XCTAssertNotNil(defaults, "ephemeral suite \(suiteName) could not be created")
        defer {
            defaults?.removePersistentDomain(forName: suiteName)
            Thread.sleep(forTimeInterval: 0.15)
            let plist = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Preferences/\(suiteName).plist")
            try? FileManager.default.removeItem(at: plist)
        }
        let store = PreferencesStore(defaults: defaults!)
        let loaded = store.load() // fresh install defaults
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

        // The clobber targeted here: saving the view model's whole seeded
        // copy would let its stale saveLocation revert the window's change.
        vm.setNameFilter("mine")
        vm.setStatusFilter(.seeding)
        let afterToolbar = store.load()
        XCTAssertEqual(afterToolbar.nameFilter, "mine",
                       "setNameFilter must write through")
        XCTAssertEqual(afterToolbar.statusFilter, .seeding,
                       "setStatusFilter must write through")
        XCTAssertEqual(afterToolbar.saveLocation, .folder(folderA),
                       "the toolbar's write-through must NOT clobber the window's saveLocation change")

        // The window's update merges against the store's current state.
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

        // The window's copy must track the store; the save-path provider
        // reads it at add time.
        XCTAssertEqual(model.preferences.saveLocation, .askEachTime)
        XCTAssertEqual(model.preferences.nameFilter, "mine")
    }

    // MARK: test-path guard pin

    @MainActor
    func testPreferencesHolderIsGuardedForTheTestPath() {
        // LT_SELFTEST isn't set, so the XCTest-bundle branch must catch it.
        XCTAssertTrue(PreferencesHolder.isTestPath,
                      "the test-path guard must detect the hosted XCTest run")
        // A marker written over the holder's suite name must be visible
        // through the holder's store; a .standard-backed holder could not
        // see it.
        let marker = "holder-guard-marker-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: PreferencesHolder.testSuiteName)
        XCTAssertNotNil(suite,
                        "the holder's ephemeral suite could not be created")
        suite?.set(marker, forKey: "nameFilter")
        XCTAssertEqual(PreferencesHolder.shared?.store.load().nameFilter, marker,
                       "the holder must read the ephemeral suite — a .standard-backed holder would not see this marker")
        suite?.removePersistentDomain(forName: PreferencesHolder.testSuiteName)
        Thread.sleep(forTimeInterval: 0.15)
        let plist = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(PreferencesHolder.testSuiteName).plist")
        try? FileManager.default.removeItem(at: plist)
    }
}