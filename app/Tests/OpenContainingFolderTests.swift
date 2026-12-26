import AppKit
import XCTest
@testable import LittleTorrent

// "Open Containing Folder" (enhancement, 2026-12-27) pinned
// non-vacuously: the pure enablement derivation (any-revealable-target —
// OpenContainingFolder.swift's decision 1), the revealable-row filter, the
// three-branch folder resolution (decision 2's ordered disk check: the
// libtorrent multi-file subfolder wins when it exists; the save path is
// the single-file fallback; nil when neither is on disk — decision 3), and
// the toolbar SF Symbol (decision 4 — the StatusPill house pattern: the
// name is PINNED verbatim and PROBED at runtime against AppKit, so a
// rename drift or a missing symbol fails here, not as an empty box on
// screen).
//
// The disk check is driven through the injected `fileExists` seam (the
// GuiSaveFolderRule D6 discipline): no test touches the real filesystem,
// so no test can race with it — and the stub RECORDS the queried paths
// where the branch order is the assertion (the subfolder-before-save-path
// order test fails under a swapped-order mutation by name).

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

    // MARK: Enablement (decision 1)

    func testEnablementIsAnyRevealableTarget() {
        // The rule BOTH entry points bind: enabled when at least one row
        // has a known save path. Empty selection -> disabled (nothing to
        // address); all-nil -> disabled (the nil case cannot be opened);
        // one known path among nils -> ENABLED (any-target, the house bulk
        // rule — NOT Properties' exactly-one).
        XCTAssertFalse(OpenContainingFolder.isEnabled([]))
        XCTAssertFalse(OpenContainingFolder.isEnabled(
            [makeRow(name: "a", savePath: nil),
             makeRow(name: "b", savePath: nil)]))
        XCTAssertTrue(OpenContainingFolder.isEnabled(
            [makeRow(name: "a"), makeRow(name: "b")]))
        XCTAssertTrue(OpenContainingFolder.isEnabled(
            [makeRow(name: "a", savePath: nil), makeRow(name: "b")]))
        // The single-target case (the requirement's literal wording) is a
        // subset of the rule — a one-row selection with a path enables.
        XCTAssertTrue(OpenContainingFolder.isEnabled([makeRow(name: "a")]))
    }

    func testRevealableFiltersNilSavePathsAndPreservesOrder() {
        // DISTINCT ids — identical ids would make the filter assertion
        // vacuous (every permutation compares equal).
        let a = makeRow(id: "aaa", name: "a")
        let missing = makeRow(id: "bbb", name: "b", savePath: nil)
        let c = makeRow(id: "ccc", name: "c")
        let result = OpenContainingFolder.revealable([a, missing, c])
        // Order preserved (the bulk action's deterministic per-torrent
        // effect), nil-savePath rows dropped.
        XCTAssertEqual(result.map(\.id), ["aaa", "ccc"])
        // The enablement derivation and the filter agree by construction —
        // a divergence here would let the menu enable an action whose
        // addressed list is empty.
        XCTAssertEqual(OpenContainingFolder.isEnabled([a, missing, c]),
                       !result.isEmpty)
    }

    // MARK: Folder resolution (decisions 2 & 3)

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
        // The ORDER is the assertion: with BOTH on disk, the subfolder
        // wins (a swapped-order mutation — save path first — fails here).
        // The stub records the query order as a second, explicit proof.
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
        // No subfolder on disk (the single-file case — libtorrent places
        // the file directly in save_path): the save path itself opens.
        let url = OpenContainingFolder.folderURL(
            for: makeRow(name: "readme.txt"),
            fileExists: { $0 == self.base })
        XCTAssertEqual(url, base)
    }

    func testFolderURLIsNilWhenNeitherExists() {
        // Decision 3 (honesty): removed/moved on disk -> nil, the caller's
        // signal to report, never to claim success.
        let url = OpenContainingFolder.folderURL(
            for: makeRow(name: "gone"),
            fileExists: { _ in false })
        XCTAssertNil(url)
    }

    func testFolderURLIsNilWithoutSavePath() {
        // The nil-savePath row (decision 1's nil case) resolves to nothing
        // — even with a universally-true existence stub, there is no path
        // to check.
        let url = OpenContainingFolder.folderURL(
            for: makeRow(name: "a", savePath: nil),
            fileExists: { _ in true })
        XCTAssertNil(url)
    }

    func testFolderURLSkipsSubfolderWhenNameEmpty() {
        // Metadata not fetched (name ""): there is no subfolder NAME to
        // look for — the subfolder is never queried (the stub records the
        // queries), and the save-path fallback decides.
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

    // MARK: Toolbar symbol (decision 4)

    func testToolbarSymbolNamePinned() {
        // The name is pinned verbatim: a silent rename would otherwise
        // still "resolve" (a different valid symbol) while the toolbar's
        // meaning drifted.
        XCTAssertEqual(OpenContainingFolder.toolbarSymbolName, "folder")
    }

    func testToolbarSymbolResolvesAtRuntime() {
        // The StatusPill house pattern: availability is a fact worth
        // pinning, not an assumption — a missing SF Symbol renders as an
        // empty box.
        XCTAssertNotNil(
            NSImage(systemSymbolName: OpenContainingFolder.toolbarSymbolName,
                    accessibilityDescription: nil),
            "SF Symbol [\(OpenContainingFolder.toolbarSymbolName)] does not "
            + "resolve on this host")
    }
}