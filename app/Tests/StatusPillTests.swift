import AppKit
import XCTest
@testable import LittleTorrent

// The status-pill mapping (StatusPill.swift), pinned non-vacuously: a
// count-guarded table covers every `TorrentState` case (a silently shrunken
// table would pass vacuously), the named mappings are pinned verbatim, and
// the row wiring is probed at non-trivial states. Symbol names are also
// probed at runtime against AppKit — a missing SF Symbol renders an empty
// box, so availability is a fact worth pinning, not an assumption.

final class StatusPillTests: XCTestCase {

    // MARK: The mapping table — all ten states

    func testStatusPillMappingAllTenStates() {
        let cases: [(TorrentState, String, PillTint)] = [
            // The three named mappings:
            (.downloading, "arrow.down.circle.fill", .accent),
            (.seeding, "arrow.up.circle.fill", .green),
            (.paused, "pause.circle.fill", .secondary),
            // The rest are documented choices (StatusPill.swift's header
            // carries the per-state rationale). .stopped gets the stop
            // glyph, deliberately NOT pause.circle — that glyph means
            // "held IN the engine" now.
            (.stopped, "stop.circle.fill", .secondary),
            (.queued, "clock.fill", .secondary),
            (.checking, "arrow.triangle.2.circlepath", .secondary),
            (.checkingResumeData, "arrow.triangle.2.circlepath", .secondary),
            (.fetchingMetadata, "arrow.down.doc", .secondary),
            (.allocating, "internaldrive.fill", .secondary),
            (.moving, "arrow.right.arrow.left", .secondary),
        ]
        // Guards the table: TorrentState has exactly ten cases; a shrunken
        // case list would pass the loop vacuously.
        XCTAssertEqual(cases.count, 10)
        for (state, symbol, tint) in cases {
            let pill = StatusPill.forState(state)
            XCTAssertEqual(pill.systemImage, symbol,
                           "systemImage mismatch for \(state)")
            XCTAssertEqual(pill.tint, tint, "tint mismatch for \(state)")
        }
    }

    func testUserNamedMappingsPinnedVerbatim() {
        // Whole values, so an inverted or swapped mapping fails here by name.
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
        // Every name must resolve in this host's AppKit — a missing symbol
        // renders an empty box.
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
        // nil state = "not observed yet": NO pill — the row keeps the
        // em-dash placeholder. An unknown is not a guess.
        let fresh = TorrentRow(id: "abc", name: "", progress: 0.0, state: nil)
        XCTAssertNil(fresh.statusPill)
    }

    func testRowStatusPillWiringAtNonTrivialState() {
        // An observed state maps through `StatusPill.forState` — a row
        // extension that ignored its state fails here.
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