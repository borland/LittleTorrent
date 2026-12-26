import XCTest
@testable import LittleTorrent

// XCTest migration task, 2026-12-24: the RowPresentation formatters are PURE
// logic (decision 7 / 3c) — no engine, no window, no state — and move here
// from the `uistate` SelfTest scenario's `formatters` check, which was
// redundant with them. Every assertion pins a real value (house discipline:
// assertions assert values, not "ok"), including the non-trivial 0.4242
// probe that a rounding-blind, scale-blind, or wiring-blind formatter fails.

final class RowPresentationTests: XCTestCase {

    // MARK: progressText

    func testProgressTextDecidedValues() {
        // The three decided strings (decision 7 / 3c). 0.4242 is the
        // non-trivial value: truncation, double-scaling, or a wrong
        // rounding mode all fail HERE and only here.
        XCTAssertEqual(RowPresentation.progressText(0.0), "0.0%")
        XCTAssertEqual(RowPresentation.progressText(0.4242), "42.4%")
        XCTAssertEqual(RowPresentation.progressText(1.0), "100.0%")
    }

    func testProgressTextRoundsToOneDecimal() {
        // 42.46 rounds UP to 42.5 — a truncating formatter yields 42.4.
        XCTAssertEqual(RowPresentation.progressText(0.4246), "42.5%")
        // 42.44 stays 42.4 — rounds, does not ceil.
        XCTAssertEqual(RowPresentation.progressText(0.4244), "42.4%")
        XCTAssertEqual(RowPresentation.progressText(0.5), "50.0%")
        // 99.99 renders as 100.0 — the formatter does not special-case the
        // near-complete edge.
        XCTAssertEqual(RowPresentation.progressText(0.9999), "100.0%")
    }

    func testProgressTextIsPinnedASCII() {
        // The en_US_POSIX pin: the output is pinned ASCII (decimal point,
        // percent sign) regardless of host locale — a comma decimal
        // separator would break the decided format.
        let text = RowPresentation.progressText(0.4242)
        XCTAssertTrue(text.contains("."), "expected an ASCII decimal point in [\(text)]")
        XCTAssertFalse(text.contains(","), "unexpected comma decimal separator in [\(text)]")
        XCTAssertTrue(text.hasSuffix("%"))
    }

    // MARK: displayName

    func testDisplayNameFallback() {
        // Only the EMPTY name falls back; anything else passes through
        // verbatim (whitespace included — the check is isEmpty, not
        // isBlank).
        XCTAssertEqual(RowPresentation.displayName(""), "Fetching metadata…")
        XCTAssertEqual(RowPresentation.displayName("test1"), "test1")
        XCTAssertEqual(RowPresentation.displayName(" "), " ")
    }

    func testFetchingMetadataNamePinnedVerbatim() {
        // Pinned exactly, ellipsis included (U+2026) — three ASCII dots
        // would be a different string.
        XCTAssertEqual(RowPresentation.fetchingMetadataName, "Fetching metadata…")
        XCTAssertFalse(RowPresentation.fetchingMetadataName.contains("..."))
        XCTAssertTrue(RowPresentation.fetchingMetadataName.hasSuffix("…"))
    }

    // MARK: stateLabel — 1:1 over all nine states

    func testStateLabelAllNineStates() {
        let cases: [(TorrentState, String)] = [
            (.paused, "Paused"),
            (.checking, "Checking"),
            (.checkingResumeData, "Checking resume data"),
            (.fetchingMetadata, "Fetching metadata"),
            (.queued, "Queued"),
            (.downloading, "Downloading"),
            (.seeding, "Seeding"),
            (.allocating, "Allocating"),
            (.moving, "Moving"),
        ]
        // Guards the table itself: a silently shrunken case list would
        // vacuously pass the loop below.
        XCTAssertEqual(cases.count, 9)
        for (state, want) in cases {
            XCTAssertEqual(RowPresentation.stateLabel(state), want,
                           "stateLabel mismatch for \(state)")
        }
    }

    // MARK: TorrentState.isActive — the enablement input

    func testIsActiveMapping() {
        // The frozen protocol's mapping (TorrentStatus.swift): paused and
        // queued are NOT active; everything else is. Decision 7's
        // "freshly added torrent shows Start available" rests on .queued
        // being inactive here.
        XCTAssertFalse(TorrentState.paused.isActive)
        XCTAssertFalse(TorrentState.queued.isActive)
        let activeStates: [TorrentState] = [
            .checking, .checkingResumeData, .fetchingMetadata,
            .downloading, .seeding, .allocating, .moving,
        ]
        XCTAssertEqual(activeStates.count, 7)
        for state in activeStates {
            XCTAssertTrue(state.isActive, "\(state) should be active")
        }
    }

    // MARK: TorrentRow extension wiring

    func testRowNilStateHasNoEnablement() {
        // nil state = "not observed yet": NO enablement — NOT "paused",
        // NOT "active" (3b's raw-fact note; the retired `uistate`
        // scenario's fresh-row check pinned this against the real engine,
        // here it is pinned pure).
        let row = TorrentRow(id: "abc", name: "", progress: 0.0, state: nil)
        XCTAssertFalse(row.startEnabled)
        XCTAssertFalse(row.stopEnabled)
        XCTAssertFalse(row.pauseEnabled)
        XCTAssertNil(row.stateLabel)
        XCTAssertEqual(row.displayName, "Fetching metadata…")
        XCTAssertEqual(row.progressText, "0.0%")
    }

    func testRowQueuedEnablement() {
        // Decision 7: .queued is not active -> Start available, Stop not.
        let row = TorrentRow(id: "abc", name: "test1", progress: 0.0, state: .queued)
        XCTAssertTrue(row.startEnabled)
        XCTAssertFalse(row.stopEnabled)
        // Improvement 2: .queued is not active -> nothing to pause either.
        XCTAssertFalse(row.pauseEnabled)
        XCTAssertEqual(row.stateLabel, "Queued")
    }

    func testRowActiveStateEnablement() {
        // .downloading is active -> the reverse direction of both flags.
        let row = TorrentRow(id: "abc", name: "test1", progress: 0.4242, state: .downloading)
        XCTAssertFalse(row.startEnabled)
        XCTAssertTrue(row.stopEnabled)
        // Improvement 2: an active torrent has something to pause.
        XCTAssertTrue(row.pauseEnabled)
        XCTAssertEqual(row.stateLabel, "Downloading")
    }

    func testRowProgressTextWiringAtNonTrivialValue() {
        // The wiring probe from the retired `uistate` scenario's
        // `formatters` check, kept:
        // progress 0.0 cannot distinguish correct wiring from a mutation
        // that ignores progress or double-scales it.
        let row = TorrentRow(id: "abc", name: "test1", progress: 0.4242, state: .downloading)
        XCTAssertEqual(row.progressText, "42.4%")
    }

    func testRowDisplayNameWiring() {
        // The row's displayName goes through the fallback, not raw name.
        let empty = TorrentRow(id: "abc", name: "", progress: 0.0, state: nil)
        XCTAssertEqual(empty.displayName, "Fetching metadata…")
        let named = TorrentRow(id: "abc", name: "alpine.iso", progress: 0.0, state: nil)
        XCTAssertEqual(named.displayName, "alpine.iso")
    }
}