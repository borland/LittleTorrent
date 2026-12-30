import XCTest
@testable import LittleTorrent

// Force Start's VIEW-WIRING pins — the context menu never runs in tests, so
// the wiring is pinned against the view's SOURCE (the house source-pin
// idiom, RevealInFinderTests: the file is read from the checkout and a
// missing file THROWS, so no pin can pass vacuously).
//
// The rest of the feature is pinned where its logic lives: the enablement
// derivation in RowPresentationTests (forceStartEnabled over every state),
// the mutation sequence + record mirror in TorrentListViewModelTests /
// TorrentLibraryTests, and the real-engine proof in the selftest harness's
// `queue-limits-force-start` leg (libtorrent 2.x has no force_start handle
// method — the app composes setAutoManage(false)+resume()). This file only
// proves the menu's BUTTON binds both ends: the view-model action and the
// enablement derivation, in the standard Start/Force Start/Pause order.

final class ForceStartTests: XCTestCase {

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

    func testContextMenuOffersForceStartWiredToTheViewModel() throws {
        let source = try listViewSource()
        // The button exists, with the pinned label ...
        XCTAssertTrue(source.contains("Button(\"Force Start\")"),
                      "the context menu must offer \"Force Start\"")
        // ... its action routes through the view model's BULK forceStart
        // over the selection-aware targets (the same contract Start/Pause/
        // Stop share — a mutation that called a per-row path or dropped
        // the selection fails these pins), ...
        XCTAssertTrue(source.contains("viewModel.forceStart("),
                      "the menu action must call viewModel.forceStart")
        XCTAssertTrue(source.contains("ids: targets.map(\\.id)"),
                      "the menu action must address the selection-aware "
                      + "targets through the bulk form")
        // ... and its enablement binds the ONE derivation
        // (RowPresentation.forceStartEnabled), any-target like its
        // neighbours — never re-derived here.
        XCTAssertTrue(
            source.contains(
                ".disabled(!targets.contains { $0.forceStartEnabled })"),
            "the menu item's enablement must bind forceStartEnabled "
            + "over the targets (any-target)")
    }

    func testForceStartSitsBetweenStartAndPause() throws {
        // The menu's reading order: Force Start IS a start — the
        // queue-defying one — so it sits directly between Start and Pause.
        // The index pins are the structural proof (a reordering that moved
        // it out of the start group fails).
        let source = try listViewSource()
        guard let startRange = source.range(of: "Button(\"Start\")"),
              let forceRange = source.range(of: "Button(\"Force Start\")"),
              let pauseRange = source.range(of: "Button(\"Pause\")")
        else {
            XCTFail("the Start / Force Start / Pause buttons must all exist")
            return
        }
        XCTAssertLessThan(startRange.lowerBound, forceRange.lowerBound,
                          "Force Start must sit after Start")
        XCTAssertLessThan(forceRange.lowerBound, pauseRange.lowerBound,
                          "Force Start must sit before Pause")
    }
}