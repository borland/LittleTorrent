import XCTest
@testable import LittleTorrent

// Move to Top's VIEW-WIRING pins — the context menu never runs in tests, so
// the wiring is pinned against the view's SOURCE (the house source-pin
// idiom, RevealInFinderTests/ForceStartTests: the file is read from the
// checkout and a missing file THROWS, so no pin can pass vacuously).
//
// The rest of the feature is pinned where its logic lives: the enablement
// derivation in RowPresentationTests (moveToTopEnabled over every state),
// the engine call + unknown-id + bulk contract in
// TorrentListViewModelTests, the record-untouched persistence honesty in
// TorrentLibraryTests, and the real-engine proof in the selftest harness's
// `queue-position-top` leg (libtorrent's queue_position_top — the manager's
// own front-of-queue move — must actually reorder a queued torrent at the
// limit). This file only proves the menu's BUTTON binds both ends: the
// view-model action and the enablement derivation, in the queue-management
// group's order.

final class MoveToTopTests: XCTestCase {

    /// TorrentListView.swift located relative to THIS test file's source
    /// path — the tests run from the repo checkout, so the source tree
    /// is the addressable truth. A missing file THROWS: the pins below
    /// must never pass vacuously.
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

    func testContextMenuOffersMoveToTopWiredToTheViewModel() throws {
        let source = try listViewSource()
        // The button exists, with the pinned label ...
        XCTAssertTrue(source.contains("Button(\"Move to Top\")"),
                      "the context menu must offer \"Move to Top\"")
        // ... its action routes through the view model's BULK moveToTop
        // over the selection-aware targets (the same contract Start/Force
        // Start/Pause/Stop share — a mutation that called a per-row path
        // or dropped the selection fails these pins), ...
        XCTAssertTrue(source.contains("viewModel.moveToTop("),
                      "the menu action must call viewModel.moveToTop")
        XCTAssertTrue(source.contains("ids: targets.map(\\.id)"),
                      "the menu action must address the selection-aware "
                      + "targets through the bulk form")
        // ... and its enablement binds the ONE derivation
        // (RowPresentation.moveToTopEnabled), any-target like its
        // neighbours — never re-derived here.
        XCTAssertTrue(
            source.contains(
                ".disabled(!targets.contains { $0.moveToTopEnabled })"),
            "the menu item's enablement must bind moveToTopEnabled "
            + "over the targets (any-target)")
    }

    func testMoveToTopSitsInTheQueueManagementGroup() throws {
        // The menu's reading order: Move to Top is the queue-REORDERING
        // sibling of Force Start (it does not escape the limit — it wins
        // the next free slot), so it sits directly after Force Start and
        // before Pause. The index pins are the structural proof (a
        // reordering that moved it out of the queue group fails).
        let source = try listViewSource()
        guard let forceRange = source.range(of: "Button(\"Force Start\")"),
              let topRange = source.range(of: "Button(\"Move to Top\")"),
              let pauseRange = source.range(of: "Button(\"Pause\")")
        else {
            XCTFail("the Force Start / Move to Top / Pause buttons must "
                    + "all exist")
            return
        }
        XCTAssertLessThan(forceRange.lowerBound, topRange.lowerBound,
                          "Move to Top must sit after Force Start")
        XCTAssertLessThan(topRange.lowerBound, pauseRange.lowerBound,
                          "Move to Top must sit before Pause")
    }
}