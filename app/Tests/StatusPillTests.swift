import AppKit
import XCTest
@testable import LittleTorrent

// Minor Aesthetics (improvements.md 2026-12-27): the status-pill mapping
// (StatusPill.swift) pinned non-vacuously — every one of the nine
// `TorrentState` cases gets a (symbol, tint) assertion from a guarded
// table (a silently shrunken table would pass vacuously — the count guard
// is the same discipline as RowPresentationTests' stateLabel table), the
// user's three NAMED mappings are pinned verbatim, and the row wiring is
// probed at a non-trivial state (nil state -> NO pill; an observed state ->
// the table's value — a mapping-blind or wiring-blind row extension fails
// here).
//
// The symbol names are additionally PROBED at runtime against AppKit
// (NSImage(systemSymbolName:) non-nil): a missing SF Symbol renders as an
// empty box, so availability is a fact worth pinning, not an assumption.

final class StatusPillTests: XCTestCase {

    // MARK: The mapping table — all nine states

    func testStatusPillMappingAllNineStates() {
        let cases: [(TorrentState, String, PillTint)] = [
            // The user's three named mappings (improvements.md verbatim):
            (.downloading, "arrow.down.circle.fill", .accent),
            (.seeding, "arrow.up.circle.fill", .green),
            (.paused, "pause.circle.fill", .secondary),
            // The remaining six — the documented choices (StatusPill.swift's
            // file header carries the per-state rationale):
            (.queued, "clock.fill", .secondary),
            (.checking, "arrow.triangle.2.circlepath", .secondary),
            (.checkingResumeData, "arrow.triangle.2.circlepath", .secondary),
            (.fetchingMetadata, "arrow.down.doc", .secondary),
            (.allocating, "internaldrive.fill", .secondary),
            (.moving, "arrow.right.arrow.left", .secondary),
        ]
        // Guards the table itself: TorrentState has exactly nine cases
        // (frozen Engine enum); a shrunken case list would pass the loop
        // vacuously.
        XCTAssertEqual(cases.count, 9)
        for (state, symbol, tint) in cases {
            let pill = StatusPill.forState(state)
            XCTAssertEqual(pill.systemImage, symbol,
                           "systemImage mismatch for \(state)")
            XCTAssertEqual(pill.tint, tint, "tint mismatch for \(state)")
        }
    }

    func testUserNamedMappingsPinnedVerbatim() {
        // The three mappings the requirement names, as whole values — an
        // inverted or swapped mapping fails HERE by name (the mutation the
        // brief calls out: invert a pill mapping -> its test must fail).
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
        // Positive control on symbol availability: every name in the
        // mapping must resolve in this host's AppKit — a missing symbol
        // renders an empty box (the probe that selected these names ran
        // the same check before pinning them; this keeps it pinned).
        let states: [TorrentState] = [
            .paused, .checking, .checkingResumeData, .fetchingMetadata,
            .queued, .downloading, .seeding, .allocating, .moving,
        ]
        XCTAssertEqual(states.count, 9)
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
        // nil state = "not observed yet" (3b): NO pill — the row keeps the
        // em-dash placeholder text. An unknown is not a guess (the same
        // discipline as the enablement rules and F4).
        let fresh = TorrentRow(id: "abc", name: "", progress: 0.0, state: nil)
        XCTAssertNil(fresh.statusPill)
    }

    func testRowStatusPillWiringAtNonTrivialState() {
        // The wiring probe: an observed state maps through
        // `StatusPill.forState` — a row extension that ignored its state
        // (or always returned one pill) fails here.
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
    }
}