import AppKit
import XCTest
@testable import LittleTorrent

// "Open Containing Folder", pinned non-vacuously: the pure enablement
// derivation (any-revealable-target), the revealable-row filter, the
// three-branch folder resolution (the libtorrent multi-file subfolder
// wins when it exists; the save path is the single-file fallback; nil
// when neither is on disk), and the toolbar SF Symbol (pinned verbatim
// AND probed at runtime against AppKit, StatusPill-style — a rename drift
// or a missing symbol fails here, not as an empty box on screen).
//
// The disk check goes through the injected `fileExists` seam — no test
// touches the real filesystem — and the stub RECORDS the queried paths
// where the branch order is the assertion.

final class OpenContainingFolderTests: XCTestCase {

    private let base = URL(fileURLWithPath: "/tmp/lt-open-containing-folder")

    private func makeRow(
        id: TorrentID = "abc",
        name: String,
        savePath: URL? = URL(fileURLWithPath: "/tmp/lt-open-containing-folder")
    ) -> TorrentRow {
        TorrentRow(id: id, name: name, progress: 0.0, state: nil,
                   savePath: savePath)
    }

    // MARK: Enablement

    func testEnablementIsAnyRevealableTarget() {
        // Any-target — the house bulk rule, NOT Properties' exactly-one:
        // one known path among nils enables.
        XCTAssertFalse(OpenContainingFolder.isEnabled([]))
        XCTAssertFalse(OpenContainingFolder.isEnabled(
            [makeRow(name: "a", savePath: nil),
             makeRow(name: "b", savePath: nil)]))
        XCTAssertTrue(OpenContainingFolder.isEnabled(
            [makeRow(name: "a"), makeRow(name: "b")]))
        XCTAssertTrue(OpenContainingFolder.isEnabled(
            [makeRow(name: "a", savePath: nil), makeRow(name: "b")]))
        XCTAssertTrue(OpenContainingFolder.isEnabled([makeRow(name: "a")]))
    }

    func testRevealableFiltersNilSavePathsAndPreservesOrder() {
        // DISTINCT ids — identical ids would make the filter assertion
        // vacuous (every permutation compares equal).
        let a = makeRow(id: "aaa", name: "a")
        let missing = makeRow(id: "bbb", name: "b", savePath: nil)
        let c = makeRow(id: "ccc", name: "c")
        let result = OpenContainingFolder.revealable([a, missing, c])
        XCTAssertEqual(result.map(\.id), ["aaa", "ccc"])
        // The enablement derivation and the filter must agree — a
        // divergence would let the menu enable an action whose addressed
        // list is empty.
        XCTAssertEqual(OpenContainingFolder.isEnabled([a, missing, c]),
                       !result.isEmpty)
    }

    // MARK: Folder resolution

    func testFolderURLPrefersExistingSubfolder() {
        // The libtorrent multi-file convention: save_path/<name>/ exists
        // -> THAT is the containing folder (qBittorrent/Transmission
        // semantics), even though the save path itself also exists.
        let subfolder = base.appendingPathComponent("ubuntu-24.1")
        let url = OpenContainingFolder.folderURL(
            for: makeRow(name: "ubuntu-24.1"),
            fileExists: { $0 == subfolder || $0 == self.base })
        XCTAssertEqual(url, subfolder)
    }

    func testFolderURLChecksSubfolderBeforeSavePath() {
        // The ORDER is the assertion: with BOTH on disk the subfolder wins
        // — a swapped-order mutation fails here. The stub records the query
        // order as a second, explicit proof.
        let subfolder = base.appendingPathComponent("ubuntu-24.1")
        var queried: [URL] = []
        let url = OpenContainingFolder.folderURL(
            for: makeRow(name: "ubuntu-24.1"),
            fileExists: { candidate in
                queried.append(candidate)
                return candidate == subfolder || candidate == self.base
            })
        XCTAssertEqual(url, subfolder)
        XCTAssertEqual(queried, [subfolder],
                       "the subfolder must be checked FIRST")
    }

    func testFolderURLFallsBackToSavePathForSingleFile() {
        // The single-file case: libtorrent places the file directly in
        // save_path, so the save path itself opens.
        let url = OpenContainingFolder.folderURL(
            for: makeRow(name: "readme.txt"),
            fileExists: { $0 == self.base })
        XCTAssertEqual(url, base)
    }

    func testFolderURLIsNilWhenNeitherExists() {
        // Removed/moved on disk -> nil: the caller's signal to report,
        // never to claim success.
        let url = OpenContainingFolder.folderURL(
            for: makeRow(name: "gone"),
            fileExists: { _ in false })
        XCTAssertNil(url)
    }

    func testFolderURLIsNilWithoutSavePath() {
        // No save path to check — even a universally-true existence stub
        // yields nothing.
        let url = OpenContainingFolder.folderURL(
            for: makeRow(name: "a", savePath: nil),
            fileExists: { _ in true })
        XCTAssertNil(url)
    }

    func testFolderURLSkipsSubfolderWhenNameEmpty() {
        // Metadata not fetched (name ""): there's no subfolder NAME to look
        // for, so the subfolder is never queried.
        var queried: [URL] = []
        let url = OpenContainingFolder.folderURL(
            for: makeRow(name: ""),
            fileExists: { candidate in
                queried.append(candidate)
                return candidate == self.base
            })
        XCTAssertEqual(url, base)
        XCTAssertEqual(queried, [base],
                       "an empty name must not query a subfolder path")
    }

    // MARK: Toolbar symbol

    func testToolbarSymbolNamePinned() {
        // Pinned verbatim: a silent rename would still "resolve" (a
        // different valid symbol) while the toolbar's meaning drifted.
        XCTAssertEqual(OpenContainingFolder.toolbarSymbolName, "folder")
    }

    func testToolbarSymbolResolvesAtRuntime() {
        // A missing SF Symbol renders as an empty box — availability is a
        // fact worth pinning.
        XCTAssertNotNil(
            NSImage(systemSymbolName: OpenContainingFolder.toolbarSymbolName,
                    accessibilityDescription: nil),
            "SF Symbol [\(OpenContainingFolder.toolbarSymbolName)] does not "
            + "resolve on this host")
    }
}