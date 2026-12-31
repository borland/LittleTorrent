import AppKit
import XCTest
@testable import LittleTorrent

// The status-pill mapping, including a runtime check that every SF Symbol
// name resolves — a missing symbol renders an empty box.

final class StatusPillTests: XCTestCase {

    // MARK: mapping table

    func testStatusPillMappingAllTenStates() {
        let cases: [(TorrentState, String, PillTint)] = [
            (.downloading, "arrow.down.circle.fill", .accent),
            (.seeding, "arrow.up.circle.fill", .green),
            (.paused, "pause.circle.fill", .secondary),
            // .stopped gets the stop glyph, not pause.circle — that glyph
            // means "held in the engine" now.
            (.stopped, "stop.circle.fill", .secondary),
            (.queued, "clock.fill", .secondary),
            (.checking, "arrow.triangle.2.circlepath", .secondary),
            (.checkingResumeData, "arrow.triangle.2.circlepath", .secondary),
            (.fetchingMetadata, "arrow.down.doc", .secondary),
            (.allocating, "internaldrive.fill", .secondary),
            (.moving, "arrow.right.arrow.left", .secondary),
        ]
        // TorrentState has exactly ten cases; a shrunken list would pass
        // the loop vacuously.
        XCTAssertEqual(cases.count, 10)
        for (state, symbol, tint) in cases {
            let pill = StatusPill.forState(state)
            XCTAssertEqual(pill.systemImage, symbol,
                           "systemImage mismatch for \(state)")
            XCTAssertEqual(pill.tint, tint, "tint mismatch for \(state)")
        }
    }

    func testUserNamedMappingsPinnedVerbatim() {
        // Whole values, so an inverted or swapped mapping fails by name.
        XCTAssertEqual(
            StatusPill.forState(.downloading),
            StatusPill(systemImage: "arrow.down.circle.fill", tint: .accent))
        XCTAssertEqual(
            StatusPill.forState(.seeding),
            StatusPill(systemImage: "arrow.up.circle.fill", tint: .green))
        XCTAssertEqual(
            StatusPill.forState(.paused),
            StatusPill(systemImage: "pause.circle.fill", tint: .secondary))
    }

    func testAllPillSymbolsResolveAtRuntime() {
        // A missing symbol renders an empty box.
        let states: [TorrentState] = [
            .paused, .stopped, .checking, .checkingResumeData,
            .fetchingMetadata, .queued, .downloading, .seeding,
            .allocating, .moving,
        ]
        XCTAssertEqual(states.count, 10)
        for state in states {
            let pill = StatusPill.forState(state)
            XCTAssertNotNil(
                NSImage(systemSymbolName: pill.systemImage,
                        accessibilityDescription: nil),
                "SF Symbol [\(pill.systemImage)] (for \(state)) does not "
                + "resolve on this host")
        }
    }

    // MARK: Row wiring

    func testRowStatusPillNilStateHasNoPill() {
        // A nil state is "not observed yet" — no pill, just the em-dash.
        let fresh = TorrentRow(id: "abc", name: "", progress: 0.0, state: nil)
        XCTAssertNil(fresh.statusPill)
    }

    func testRowStatusPillWiringAtNonTrivialState() {
        let seeding = TorrentRow(id: "abc", name: "test1", progress: 1.0,
                                 state: .seeding)
        XCTAssertEqual(seeding.statusPill,
                       StatusPill(systemImage: "arrow.up.circle.fill",
                                  tint: .green))
        let downloading = TorrentRow(id: "abc", name: "test1",
                                     progress: 0.4242, state: .downloading)
        XCTAssertEqual(downloading.statusPill,
                       StatusPill(systemImage: "arrow.down.circle.fill",
                                  tint: .accent))
        let stopped = TorrentRow(id: "abc", name: "test1",
                                 progress: 0.5, state: .stopped)
        XCTAssertEqual(stopped.statusPill,
                       StatusPill(systemImage: "stop.circle.fill",
                                  tint: .secondary))
    }
}