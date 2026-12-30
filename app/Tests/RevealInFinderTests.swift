import AppKit
import XCTest
@testable import LittleTorrent

// "Reveal in Finder", pinned non-vacuously: the pure enablement derivation
// (any-revealable-target), the revealable-row filter, the ordered
// target resolution (the libtorrent on-disk item wins when it exists —
// FILE for a completed single-file torrent, FOLDER for a multi-file
// torrent; then the mid-download ".part" file; the save path is the
// fallback; nil when nothing is on disk), the one-call/dedupe selection
// seam, the action title and alert wording
// (byte-pinned), the view's select-not-open wiring (source-pinned), and
// the toolbar SF Symbol (pinned verbatim AND probed at runtime against
// AppKit, StatusPill-style — a rename drift or a missing symbol fails
// here, not as an empty box on screen).
//
// The disk check goes through the injected `fileExists` seam and the
// platform action through the injected `select` seam — no test ever
// touches the real filesystem OR the real Finder (a test calling the real
// NSWorkspace would hijack the user's Finder windows). Where the branch
// order or the call count is the assertion, the stub RECORDS.

final class RevealInFinderTests: XCTestCase {

    private let base = URL(fileURLWithPath: "/tmp/lt-reveal-in-finder")

    private func makeRow(
        id: TorrentID = "abc",
        name: String,
        savePath: URL? = URL(fileURLWithPath: "/tmp/lt-reveal-in-finder")
    ) -> TorrentRow {
        TorrentRow(id: id, name: name, progress: 0.0, state: nil,
                   savePath: savePath)
    }

    // MARK: Enablement

    func testEnablementIsAnyRevealableTarget() {
        // Any-target — the house bulk rule, NOT Properties' exactly-one:
        // one known path among nils enables.
        XCTAssertFalse(RevealInFinder.isEnabled([]))
        XCTAssertFalse(RevealInFinder.isEnabled(
            [makeRow(name: "a", savePath: nil),
             makeRow(name: "b", savePath: nil)]))
        XCTAssertTrue(RevealInFinder.isEnabled(
            [makeRow(name: "a"), makeRow(name: "b")]))
        XCTAssertTrue(RevealInFinder.isEnabled(
            [makeRow(name: "a", savePath: nil), makeRow(name: "b")]))
        XCTAssertTrue(RevealInFinder.isEnabled([makeRow(name: "a")]))
    }

    func testRevealableFiltersNilSavePathsAndPreservesOrder() {
        // DISTINCT ids — identical ids would make the filter assertion
        // vacuous (every permutation compares equal).
        let a = makeRow(id: "aaa", name: "a")
        let missing = makeRow(id: "bbb", name: "b", savePath: nil)
        let c = makeRow(id: "ccc", name: "c")
        let result = RevealInFinder.revealable([a, missing, c])
        XCTAssertEqual(result.map(\.id), ["aaa", "ccc"])
        // The enablement derivation and the filter must agree — a
        // divergence would let the menu enable an action whose addressed
        // list is empty.
        XCTAssertEqual(RevealInFinder.isEnabled([a, missing, c]),
                       !result.isEmpty)
    }

    // MARK: Target resolution

    func testTargetURLPrefersExistingNamedItem() {
        // The libtorrent multi-file convention: save_path/<name>/ exists
        // -> THAT is the reveal target (qBittorrent/Transmission
        // semantics), even though the save path itself also exists.
        let subfolder = base.appendingPathComponent("ubuntu-24.1")
        let url = RevealInFinder.targetURL(
            for: makeRow(name: "ubuntu-24.1"),
            fileExists: { $0 == subfolder || $0 == self.base })
        XCTAssertEqual(url, subfolder)
    }

    func testTargetURLChecksNamedItemBeforeSavePath() {
        // The ORDER is the assertion: with BOTH on disk the named item
        // wins — a swapped-order mutation fails here. The stub records
        // the query order as a second, explicit proof.
        let subfolder = base.appendingPathComponent("ubuntu-24.1")
        var queried: [URL] = []
        let url = RevealInFinder.targetURL(
            for: makeRow(name: "ubuntu-24.1"),
            fileExists: { candidate in
                queried.append(candidate)
                return candidate == subfolder || candidate == self.base
            })
        XCTAssertEqual(url, subfolder)
        XCTAssertEqual(queried, [subfolder],
                       "the named item must be checked FIRST")
    }

    func testTargetURLSelectsTheFileForACompletedSingleFile() {
        // The single-file case, COMPLETED: `save_path/<name>` exists as
        // the FILE itself — selecting the FILE is the correct reveal.
        // (Opening it would launch its app; the action selects, never
        // opens — pinned by the seam and the view-source tests below.)
        let file = base.appendingPathComponent("movie.mkv")
        let url = RevealInFinder.targetURL(
            for: makeRow(name: "movie.mkv"),
            fileExists: { $0 == file || $0 == self.base })
        XCTAssertEqual(url, file,
                       "a completed single-file torrent reveals its own file")
    }

    func testTargetURLFallsBackToSavePathWhenNamedItemAbsent() {
        // Neither the named item NOR its ".part" name is on disk — the
        // honest fallback for a multi-file subfolder libtorrent has not
        // created yet. The save folder is inside-of-which the item lives.
        let url = RevealInFinder.targetURL(
            for: makeRow(name: "file.mkv"),
            fileExists: { $0 == self.base })
        XCTAssertEqual(url, base)
    }

    func testTargetURLSelectsThePartialFileMidDownload() {
        // The mid-download single-file case: the canonical name is NOT
        // on disk, but the ".part" file IS (PartFileNaming's suffix on
        // the leaf) — SELECTING the partial file is the reveal; falling
        // back to the folder would only open the folder, which is the
        // bug this branch fixes. The stub records the query order: the
        // partial check must come BEFORE the save-path fallback.
        let partial = base.appendingPathComponent("movie.mkv.part")
        var queried: [URL] = []
        let url = RevealInFinder.targetURL(
            for: makeRow(name: "movie.mkv"),
            fileExists: { candidate in
                queried.append(candidate)
                return candidate == partial || candidate == self.base
            })
        XCTAssertEqual(url, partial,
                       "a mid-download torrent reveals its .part file")
        XCTAssertEqual(queried,
                       [base.appendingPathComponent("movie.mkv"), partial],
                       "canonical name first, then its .part name")
    }

    func testTargetURLIsNilWhenNeitherExists() {
        // Removed/moved on disk -> nil: the caller's signal to report,
        // never to claim success.
        let url = RevealInFinder.targetURL(
            for: makeRow(name: "gone"),
            fileExists: { _ in false })
        XCTAssertNil(url)
    }

    func testTargetURLIsNilWithoutSavePath() {
        // No save path to check — even a universally-true existence stub
        // yields nothing.
        let url = RevealInFinder.targetURL(
            for: makeRow(name: "a", savePath: nil),
            fileExists: { _ in true })
        XCTAssertNil(url)
    }

    func testTargetURLSkipsNamedItemWhenNameEmpty() {
        // Metadata not fetched (name ""): there's no item NAME to look
        // for, so the named path is never queried.
        var queried: [URL] = []
        let url = RevealInFinder.targetURL(
            for: makeRow(name: ""),
            fileExists: { candidate in
                queried.append(candidate)
                return candidate == self.base
            })
        XCTAssertEqual(url, base)
        XCTAssertEqual(queried, [base],
                       "an empty name must not query a named path")
    }

    // MARK: The selection seam — one call, deduped, honest misses

    func testRevealSelectsAllResolvedItemsInExactlyOneCall() {
        // Three rows, two distinct targets (a and b share a folder):
        // the selection MUST be ONE call with the DEDUPED array —
        // one Finder window with everything selected, the item(s) on
        // disk. Order preserved.
        let dirA = base.appendingPathComponent("shared")
        let dirC = base.appendingPathComponent("other")
        var calls: [[URL]] = []
        let missing = RevealInFinder.reveal(
            [makeRow(id: "a", name: "shared"),
             makeRow(id: "b", name: "shared"),
             makeRow(id: "c", name: "other")],
            fileExists: { $0 == dirA || $0 == dirC || $0 == self.base },
            select: { urls in calls.append(urls) })
        XCTAssertEqual(calls.count, 1,
                       "multi-row selection must be ONE call, not one per row")
        XCTAssertEqual(calls.first, [dirA, dirC],
                       "deduped, order-preserving full array")
        XCTAssertTrue(missing.isEmpty)
    }

    func testRevealMakesNoCallWhenNothingResolves() {
        // Nothing on disk -> Finder is never asked (an empty selection
        // would be a window with nothing in it); every name is reported.
        var calls = 0
        let missing = RevealInFinder.reveal(
            [makeRow(id: "a", name: "gone"), makeRow(id: "b", name: "also-gone")],
            fileExists: { _ in false },
            select: { _ in calls += 1 })
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(missing, ["gone", "also-gone"])
    }

    func testRevealSeparatesResolvedFromMissing() {
        // Mixed selection: the resolvable one is selected, the missing
        // one is reported by display name — no silent drop either way.
        let dirA = base.appendingPathComponent("kept")
        var calls: [[URL]] = []
        let missing = RevealInFinder.reveal(
            [makeRow(id: "a", name: "kept"), makeRow(id: "b", name: "vanished")],
            fileExists: { $0 == dirA },
            select: { urls in calls.append(urls) })
        XCTAssertEqual(calls, [[dirA]])
        XCTAssertEqual(missing, ["vanished"])
    }

    // MARK: Action title + alert wording (byte-pinned)

    func testActionTitlePinned() {
        // The feature's name, verbatim: a silent drift of the menu title,
        // tooltip, or accessibility label fails here.
        XCTAssertEqual(RevealInFinder.actionTitle, "Reveal in Finder")
    }

    func testMissingItemsMessagePinned() {
        // The alert copy, byte-pinned: names the FEATURE and Finder,
        // states the cause (nothing on disk), and claims nothing about
        // what the Finder call did (it returns void — no success signal
        // exists to claim).
        XCTAssertEqual(
            RevealInFinder.missingItemsMessage(["alpha", "beta"]),
            "Could not reveal in Finder — nothing on disk for: alpha, beta")
        XCTAssertTrue(RevealInFinder.missingItemsMessage(["alpha"])
                        .localizedCaseInsensitiveContains(
                            RevealInFinder.actionTitle),
                      "the alert copy must name the feature")
    }

    // MARK: View wiring (source-pinned — the view never runs in tests)

    /// TorrentListView.swift located relative to THIS test file's source
    /// path — the tests run from the repo checkout, so the source tree
    /// is the addressable truth (ThemeTests' catalog idiom). A missing
    /// file THROWS: the pins below must never pass vacuously.
    private func listViewSource(
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> String {
        let url = URL(fileURLWithPath: "\(file)")
            .deletingLastPathComponent()
            .appendingPathComponent("../Sources/UI/TorrentListView.swift")
        let source = try String(
            contentsOf: url, encoding: .utf8)
        XCTAssertFalse(source.isEmpty, "view source read empty",
                       file: file, line: line)
        return source
    }

    func testViewRevealsWithSelectNotOpen() throws {
        // The action-switch pin: the view must call
        // `activateFileViewerSelecting` (select, never open) and must
        // NOT call `NSWorkspace.open` anywhere (open would launch a
        // single-file torrent's own app — the movie bug).
        let source = try listViewSource()
        XCTAssertTrue(source.contains("activateFileViewerSelecting"),
                      "the view must reveal via activateFileViewerSelecting")
        XCTAssertFalse(source.contains("NSWorkspace.shared.open("),
                       "the view must never OPEN a resolved item")
    }

    func testViewBindsTheActionTitleConstant() throws {
        // The menu title AND the toolbar's tooltip + accessibility label
        // all bind the ONE constant — no literal can drift from it.
        let source = try listViewSource()
        XCTAssertTrue(source.contains("Button(RevealInFinder.actionTitle)"),
                      "the context-menu item binds actionTitle")
        XCTAssertEqual(
            source.components(separatedBy: "RevealInFinder.actionTitle")
                .count - 1,
            3,
            "actionTitle must back exactly the menu title, the help "
            + "tooltip, and the accessibility label")
    }

    func testNoContainingFolderStringsRemainInView() throws {
        // The rename pin: neither the old feature name nor the old alert
        // copy survives in the view's source — user-facing or otherwise.
        let source = try listViewSource().lowercased()
        XCTAssertFalse(source.contains("containing folder"),
                       "\"containing folder\" must not survive anywhere "
                       + "in the view")
        XCTAssertFalse(source.contains("could not open"),
                       "the old open-failure alert copy must not survive")
    }

    // MARK: Toolbar symbol

    func testToolbarSymbolNamePinned() {
        // Pinned verbatim: a silent rename would still "resolve" (a
        // different valid symbol) while the toolbar's meaning drifted.
        XCTAssertEqual(RevealInFinder.toolbarSymbolName, "folder")
    }

    func testToolbarSymbolResolvesAtRuntime() {
        // A missing SF Symbol renders as an empty box — availability is a
        // fact worth pinning.
        XCTAssertNotNil(
            NSImage(systemSymbolName: RevealInFinder.toolbarSymbolName,
                    accessibilityDescription: nil),
            "SF Symbol [\(RevealInFinder.toolbarSymbolName)] does not "
            + "resolve on this host")
    }
}