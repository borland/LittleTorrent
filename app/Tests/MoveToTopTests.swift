import XCTest
@testable import LittleTorrent

// Move to Top's view wiring, pinned against the view's source because the
// context menu never runs in tests. A missing source file throws, so no pin
// can pass vacuously.

final class MoveToTopTests: XCTestCase {

    /// Source located relative to this test file so pins never pass
    /// vacuously.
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
        XCTAssertTrue(source.contains("Button(\"Move to Top\")"),
                      "the context menu must offer \"Move to Top\"")
        XCTAssertTrue(source.contains("viewModel.moveToTop("),
                      "the menu action must call viewModel.moveToTop")
        XCTAssertTrue(source.contains("ids: targets.map(\\.id)"),
                      "the menu action must address the selection-aware "
                      + "targets through the bulk form")
        XCTAssertTrue(
            source.contains(
                ".disabled(!targets.contains { $0.moveToTopEnabled })"),
            "the menu item's enablement must bind moveToTopEnabled "
            + "over the targets (any-target)")
    }

    func testMoveToTopSitsInTheQueueManagementGroup() throws {
        // Move to Top is the queue-reordering sibling of Force Start (it
        // wins the next free slot rather than escaping the limit), so it
        // belongs between Force Start and Pause.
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