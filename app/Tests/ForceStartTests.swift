import XCTest
@testable import LittleTorrent

// Force Start's view wiring, pinned against the view's source because the
// context menu never runs in tests. A missing source file throws, so no pin
// can pass vacuously.

final class ForceStartTests: XCTestCase {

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

    func testContextMenuOffersForceStartWiredToTheViewModel() throws {
        let source = try listViewSource()
        XCTAssertTrue(source.contains("Button(\"Force Start\")"),
                      "the context menu must offer \"Force Start\"")
        XCTAssertTrue(source.contains("viewModel.forceStart("),
                      "the menu action must call viewModel.forceStart")
        XCTAssertTrue(source.contains("ids: targets.map(\\.id)"),
                      "the menu action must address the selection-aware "
                      + "targets through the bulk form")
        XCTAssertTrue(
            source.contains(
                ".disabled(!targets.contains { $0.forceStartEnabled })"),
            "the menu item's enablement must bind forceStartEnabled "
            + "over the targets (any-target)")
    }

    func testForceStartSitsBetweenStartAndMoveToTop() throws {
        // Force Start is the queue-defying start, so it belongs between
        // Start and Move to Top (the queue-reordering sibling).
        let source = try listViewSource()
        guard let startRange = source.range(of: "Button(\"Start\")"),
              let forceRange = source.range(of: "Button(\"Force Start\")"),
              let topRange = source.range(of: "Button(\"Move to Top\")")
        else {
            XCTFail("the Start / Force Start / Move to Top buttons must "
                    + "all exist")
            return
        }
        XCTAssertLessThan(startRange.lowerBound, forceRange.lowerBound,
                          "Force Start must sit after Start")
        XCTAssertLessThan(forceRange.lowerBound, topRange.lowerBound,
                          "Force Start must sit before Move to Top")
    }
}