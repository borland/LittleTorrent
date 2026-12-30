import AppKit
import XCTest
@testable import LittleTorrent

// The toolbar Remove button, pinned non-vacuously: the pure partition
// derivation (proven-incomplete -> delete, everything else -> keep), the
// title/symbol/help constants (byte-pinned), the SF Symbol's runtime
// availability (StatusPill/RevealInFinder-style probe — a rename drift or a
// missing symbol fails here, not as an empty box on screen), and the view's
// wiring (source-pinned — the view never runs in tests): the button must
// bind the ONE derivation over the VISIBLE selection, disable on an empty
// selection, and dispatch the two bulk removes keep-files-FIRST — the
// context menu already contains "viewModel.remove(" strings, so the pins
// must be Remove-specific.
//
// THE PARTITION IS A DATA-LOSS PIN, so it is pinned per state rather than
// per side: every state that can coexist with COMPLETE data on disk must
// land on the keep side. `LibTorrentTorrent.mapStatus` lets the paused flag
// WIN over `state_t`, so a complete paused/queued torrent reads `.paused` /
// `.queued`, never `.seeding` — `testPausedCompleteRowKeepsFiles` and
// `testQueuedCompleteRowKeepsFiles` are the pins that keep that from
// regressing into "not .seeding deletes".

final class RemoveSelectionTests: XCTestCase {

    private func makeRow(
        id: TorrentID = "abc",
        state: TorrentState?,
        progress: Double = 0.0
    ) -> TorrentRow {
        TorrentRow(id: id, name: id, progress: progress, state: state)
    }

    // MARK: Partition derivation

    func testPartitionIsEmptyForEmptySelection() {
        let plan = RemoveSelection.partition([])
        XCTAssertTrue(plan.keepFiles.isEmpty)
        XCTAssertTrue(plan.deleteFiles.isEmpty)
    }

    func testCompleteRowKeepsFiles() {
        // `.seeding` is complete by the rename pass's own verdict (it has
        // already stripped the ".part" names at that state) — the
        // requirement's keep half. Pinned at BOTH progresses: seeding with
        // a stale/zero progress still keeps (nothing here may lean on
        // progress for completeness).
        for progress: Double in [0.0, 1.0] {
            let plan = RemoveSelection.partition(
                [makeRow(id: "a", state: .seeding, progress: progress)])
            XCTAssertEqual(plan.keepFiles, ["a"],
                           "a seeding torrent (progress \(progress)) must keep files")
            XCTAssertTrue(plan.deleteFiles.isEmpty)
        }
    }

    // MARK: The complete-data-on-disk states must ALL keep (data-loss pins)

    func testPausedCompleteRowKeepsFiles() {
        // THE DATA-LOSS PIN. `mapStatus` derives a paused torrent's state
        // from the paused flag, discarding `state_t` — so a COMPLETE torrent
        // the user paused reads `.paused`, never `.seeding`. It must still
        // keep its files: deleting them would destroy a finished download.
        let plan = RemoveSelection.partition(
            [makeRow(id: "a", state: .paused, progress: 1.0)])
        XCTAssertEqual(plan.keepFiles, ["a"],
                       "a COMPLETE paused torrent must keep its files — its "
                    + "state reads .paused, not .seeding")
        XCTAssertTrue(plan.deleteFiles.isEmpty)
    }

    func testQueuedCompleteRowKeepsFiles() {
        // Same derivation, the queue-manager flavour: paused + auto-managed
        // reads `.queued` (mapStatus), complete or not.
        let plan = RemoveSelection.partition(
            [makeRow(id: "a", state: .queued, progress: 1.0)])
        XCTAssertEqual(plan.keepFiles, ["a"],
                       "a COMPLETE queued torrent must keep its files")
        XCTAssertTrue(plan.deleteFiles.isEmpty)
    }

    func testVerificationAndMoveStatesKeepFiles() {
        // A RE-CHECK of complete data reports `.checking` /
        // `.checkingResumeData` (resume data is verified before a finished
        // torrent seeds again), and `.moving` can carry complete data —
        // none of them proves the data partial, so none may delete. Pinned
        // at BOTH progresses: a verifying torrent's progress is the check's
        // own, so even a partial-looking one keeps.
        for unverifiable: TorrentState in [.checking, .checkingResumeData,
                                           .moving] {
            for progress: Double in [0.0, 0.5, 1.0] {
                let plan = RemoveSelection.partition(
                    [makeRow(id: "a", state: unverifiable, progress: progress)])
                XCTAssertEqual(
                    plan.keepFiles, ["a"],
                    "a \(unverifiable) row (progress \(progress)) must keep "
                    + "its files — it does not prove the data incomplete")
                XCTAssertTrue(plan.deleteFiles.isEmpty)
            }
        }
    }

    func testPausedAndQueuedPartialRowsDeleteFiles() {
        // The hold states ARE deletable once the row's own progress settles
        // them as partial — this is the requirement's delete half for the
        // common "downloaded halfway, then paused" case.
        for held: TorrentState in [.paused, .queued] {
            let plan = RemoveSelection.partition(
                [makeRow(id: "a", state: held, progress: 0.42)])
            XCTAssertEqual(plan.deleteFiles, ["a"],
                           "a partial \(held) torrent must delete its files")
            XCTAssertTrue(plan.keepFiles.isEmpty)
        }
    }

    func testAbsentDataStatesDeleteFiles() {
        // libtorrent's own state_t says the wanted data is not all present
        // — no progress reading needed.
        for incomplete: TorrentState in [.downloading, .fetchingMetadata,
                                         .allocating] {
            let plan = RemoveSelection.partition(
                [makeRow(id: "a", state: incomplete, progress: 0.0)])
            XCTAssertEqual(plan.deleteFiles, ["a"],
                           "an incomplete torrent (\(incomplete)) must delete its files")
            XCTAssertTrue(plan.keepFiles.isEmpty)
        }
    }

    func testNilStateKeepsFiles() {
        // Nil-state honesty (RowPresentation/StartStopToggle: an unobserved
        // state claims no action) applied to a DESTRUCTIVE action: an
        // unobserved row has not been observed incomplete. This also closes
        // the restart window — `appendRow` re-adds a COMPLETE torrent with
        // progress 0.0 and state nil until the first poll tick.
        for progress: Double in [0.0, 1.0] {
            let plan = RemoveSelection.partition(
                [makeRow(id: "a", state: nil, progress: progress)])
            XCTAssertEqual(plan.keepFiles, ["a"],
                           "an unobserved row must keep its files")
            XCTAssertTrue(plan.deleteFiles.isEmpty)
        }
    }

    func testStoppedRowKeepsFiles() {
        // The truthful-partition pin: a stopped row's files CANNOT be
        // deleted (no engine presence — the view model's documented
        // limitation), so stopped rows route to the KEEP side. A
        // derivation that put them on the delete side would have the
        // button claim a deletion that cannot happen.
        let plan = RemoveSelection.partition(
            [makeRow(id: "a", state: .stopped, progress: 0.0)])
        XCTAssertEqual(plan.keepFiles, ["a"])
        XCTAssertTrue(plan.deleteFiles.isEmpty,
                      "a stopped row must NOT be on the delete side — its "
                    + "files cannot be deleted")
    }

    func testEveryStateLandsOnOneSideOnly() {
        // Exhaustive sweep: every TorrentState case, at a partial and a
        // complete progress, partitions into EXACTLY one side (a state
        // missing from `isKnownIncomplete`'s switch would compile only
        // because of a default — this pin makes both sides observable).
        let all: [TorrentState] = [.paused, .stopped, .checking,
                                   .checkingResumeData, .fetchingMetadata,
                                   .queued, .downloading, .seeding,
                                   .allocating, .moving]
        for state in all {
            for progress: Double in [0.0, 1.0] {
                let plan = RemoveSelection.partition(
                    [makeRow(id: "a", state: state, progress: progress)])
                let onKeep = plan.keepFiles == ["a"]
                let onDelete = plan.deleteFiles == ["a"]
                XCTAssertTrue(onKeep != onDelete,
                              "state \(state) at progress \(progress) must "
                            + "land on exactly one side")
            }
        }
    }

    func testMixedSelectionPartitionsWithOrderPreserved() {
        // Order preserved within each side (the bulk loop's per-torrent
        // effects stay deterministic), sides independent of each other.
        let plan = RemoveSelection.partition([
            makeRow(id: "a", state: .downloading, progress: 0.3),
            makeRow(id: "b", state: .seeding, progress: 1.0),
            makeRow(id: "c", state: .stopped, progress: 0.0),
            makeRow(id: "d", state: nil, progress: 0.0),
            makeRow(id: "e", state: .paused, progress: 1.0),
            makeRow(id: "f", state: .paused, progress: 0.2),
        ])
        XCTAssertEqual(plan.keepFiles, ["b", "c", "d", "e"])
        XCTAssertEqual(plan.deleteFiles, ["a", "f"])
    }

    func testPartitionSpreadExercisesBothSides() {
        // Non-vacuity: the mixed selection above must populate BOTH
        // sides — a partition that dumped everything on one side would
        // still pass the per-case pins above.
        let plan = RemoveSelection.partition([
            makeRow(id: "a", state: .downloading, progress: 0.3),
            makeRow(id: "b", state: .seeding, progress: 1.0),
        ])
        XCTAssertFalse(plan.keepFiles.isEmpty)
        XCTAssertFalse(plan.deleteFiles.isEmpty)
    }

    // MARK: Enablement

    func testEnablementIsNonEmptySelection() {
        XCTAssertFalse(RemoveSelection.isEnabled([]))
        // Every row is removable in every state — nothing is
        // state-gated (the complete, the stopped, and the unobserved
        // alike: the row is dropped, only the file handling differs).
        for state: TorrentState? in [nil, .seeding, .stopped, .downloading] {
            XCTAssertTrue(
                RemoveSelection.isEnabled([makeRow(id: "a", state: state)]),
                "a non-empty selection must enable Remove (state: "
                    + "\(String(describing: state)))")
        }
    }

    // MARK: Titles + symbols (byte-pinned)

    func testTitlesPinned() {
        // The same word the context menu's removal item uses.
        XCTAssertEqual(RemoveSelection.actionTitle, "Remove")
        // The tooltip carries the conditional file handling in full —
        // pinned byte-for-byte: it is the user-facing statement of what
        // the button does to files, and it must not promise a deletion the
        // conservative partition does not perform.
        XCTAssertEqual(
            RemoveSelection.helpDetail,
            "Remove the selected torrents from the app — downloads known "
                + "to be incomplete have their partial (.part) files "
                + "deleted; complete, stopped, or not-yet-observed torrents "
                + "keep theirs.")
    }

    func testSymbolNamesPinned() {
        // Pinned verbatim: a silent rename would still "resolve"
        // (a different valid symbol) while the toolbar's meaning
        // drifted.
        XCTAssertEqual(RemoveSelection.toolbarSymbolName, "trash")
    }

    func testSymbolsResolveAtRuntime() {
        // A missing SF Symbol renders as an empty box — availability
        // is a fact worth pinning.
        XCTAssertNotNil(
            NSImage(systemSymbolName: RemoveSelection.toolbarSymbolName,
                    accessibilityDescription: nil),
            "SF Symbol [\(RemoveSelection.toolbarSymbolName)] "
            + "does not resolve on this host")
    }

    // MARK: View wiring (source-pinned — the view never runs in tests)

    /// TorrentListView.swift located relative to THIS test file's source
    /// path — the tests run from the repo checkout, so the source tree
    /// is the addressable truth (StartStopToggleTests' idiom). A missing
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

    func testViewBindsTheOneDerivationOverVisibleSelection() throws {
        // The single-derivation discipline: the toolbar button's icon,
        // tooltip, accessibility label, and enablement ALL read the
        // `RemoveSelection` constants over the VISIBLE selection
        // (never-address-a-filter-hidden-torrent, the Start/Stop and
        // Reveal toolbar buttons' discipline) — the view holds no rule
        // of its own.
        let source = try listViewSource()
        XCTAssertTrue(
            source.contains("performRemove(targets: toolbarVisibleSelection)"),
            "the Remove button must address the VISIBLE selection through "
            + "performRemove")
        XCTAssertTrue(
            source.contains("Image(systemName: RemoveSelection.toolbarSymbolName)"),
            "the toolbar icon must read the derivation's symbol constant")
        XCTAssertTrue(
            source.contains(".help(RemoveSelection.helpDetail)"),
            "the tooltip must carry the derivation's conditional-file "
            + "handling statement")
        XCTAssertTrue(
            source.contains(".accessibilityLabel(RemoveSelection.actionTitle)"),
            "the accessibility label must read the derivation's title")
        XCTAssertTrue(
            source.contains(
                ".disabled(!RemoveSelection.isEnabled(\n"
                + "                    toolbarVisibleSelection))"),
            "the button must disable exactly on an empty visible selection")
    }

    func testViewRoutesRemoveThroughTwoBulkCallsKeepFilesFirst() throws {
        // The action must dispatch through the view model's bulk
        // remove(ids:deleteFiles:) — never a direct engine call or a
        // re-derived per-row loop in the view.
        // PINNED AT THE DISPATCHER'S OWN BODY: the context menu's Remove
        // items ALSO contain "viewModel.remove(" (with
        // "targets.map(\\.id)"), so pinning those strings against the
        // whole source would pass even with the toolbar's wiring
        // removed — the pins must be Remove-specific (the plan's side
        // fields exist nowhere else).
        let source = try listViewSource()
        let body = try XCTUnwrap(
            source.range(of: "private func performRemove").map {
                String(source[$0.lowerBound...])
            },
            "performRemove is missing from the view",
            file: #file, line: #line)
        XCTAssertTrue(body.contains("RemoveSelection.partition(targets)"),
                      "the dispatcher must partition through the ONE "
                    + "derivation")
        XCTAssertTrue(
            body.contains(
                "viewModel.remove(\n"
                + "                ids: plan.keepFiles, deleteFiles: false)"),
            "the keep side must route through the bulk remove with "
            + "deleteFiles: false")
        XCTAssertTrue(
            body.contains(
                "viewModel.remove(\n"
                + "                ids: plan.deleteFiles, deleteFiles: true)"),
            "the delete side must route through the bulk remove with "
            + "deleteFiles: true")
        // The ORDER pin: the keep-files call must PRECEDE the
        // delete-files call — the fail-fast guarantee (a keep-pass
        // failure aborts before any file deletion) lives in the order.
        let keepRange = try XCTUnwrap(
            body.range(of: "plan.keepFiles"),
            "plan.keepFiles is missing from the dispatcher",
            file: #file, line: #line)
        let deleteRange = try XCTUnwrap(
            body.range(of: "plan.deleteFiles"),
            "plan.deleteFiles is missing from the dispatcher",
            file: #file, line: #line)
        XCTAssertLessThan(keepRange.lowerBound, deleteRange.lowerBound,
                          "the keep-files bulk remove must run BEFORE the "
                        + "delete-files one — the fail-fast order is "
                        + "load-bearing")
    }
}