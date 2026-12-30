import XCTest
@testable import LittleTorrent

// The RowPresentation formatters are PURE logic — no engine, no window,
// no state. Every assertion pins a real value (house discipline:
// assertions assert values, not "ok"), including the non-trivial 0.4242
// probe that a rounding-blind, scale-blind, or wiring-blind formatter
// fails.

final class RowPresentationTests: XCTestCase {

    // MARK: progressText

    func testProgressTextDecidedValues() {
        // 0.4242 is the non-trivial value: truncation, double-scaling, or
        // a wrong rounding mode all fail here.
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

    // MARK: stateLabel — 1:1 over all ten states

    func testStateLabelAllTenStates() {
        let cases: [(TorrentState, String)] = [
            (.paused, "Paused"),
            (.stopped, "Stopped"),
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
        XCTAssertEqual(cases.count, 10)
        for (state, want) in cases {
            XCTAssertEqual(RowPresentation.stateLabel(state), want,
                           "stateLabel mismatch for \(state)")
        }
    }

    // MARK: TorrentState.isActive — the enablement input

    func testIsActiveMapping() {
        // paused, queued, and STOPPED are NOT active; everything else is.
        // The Start-enablement rules rest on this: a queued torrent shows
        // Start available, a stopped one shows Start (the re-add path).
        XCTAssertFalse(TorrentState.paused.isActive)
        XCTAssertFalse(TorrentState.queued.isActive)
        XCTAssertFalse(TorrentState.stopped.isActive,
                       ".stopped is NOT active (2026-12-27 pause/stop fix) — "
                       + "the Start-enablement re-add path and the Active "
                       + "filter/footer both ride this")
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
        // NOT "active".
        let row = TorrentRow(id: "abc", name: "", progress: 0.0, state: nil)
        XCTAssertFalse(row.startEnabled)
        XCTAssertFalse(row.stopEnabled)
        XCTAssertFalse(row.pauseEnabled)
        XCTAssertFalse(row.forceStartEnabled)
        XCTAssertFalse(row.moveToTopEnabled)
        XCTAssertNil(row.stateLabel)
        XCTAssertEqual(row.displayName, "Fetching metadata…")
        XCTAssertEqual(row.progressText, "0.0%")
    }

    func testRowQueuedEnablement() {
        // .queued is not active -> Start available. Stop IS available (the
        // engine holds it; Stop is the app-level removal). And Pause IS
        // available TOO — a queued torrent is queue-eligible and Pause
        // takes it out of the queue manager's hands
        // (setAutoManage(false)+pause); the old rule
        // (pauseEnabled == isActive) disabled it, so this assertion is the
        // regression pin.
        let row = TorrentRow(id: "abc", name: "test1", progress: 0.0, state: .queued)
        XCTAssertTrue(row.startEnabled)
        XCTAssertTrue(row.stopEnabled)
        XCTAssertTrue(row.pauseEnabled,
                      "a queued torrent IS pauseable now — Pause makes the "
                      + "hold observably final (2026-12-27 pause/stop fix)")
        XCTAssertTrue(row.forceStartEnabled,
                      ".queued is THE force-start state — the torrent is "
                      + "waiting for an active slot at/over the queue "
                      + "limit, and force start is the escape hatch "
                      + "(setAutoManage(false)+resume: runs now, out of "
                      + "the queue manager's hands)")
        XCTAssertTrue(row.moveToTopEnabled,
                      ".queued is THE move-to-top state — the torrent sits "
                      + "in the queue manager's download queue, and moving "
                      + "it to the top wins the next free slot "
                      + "(moveQueuePosition(.top))")
        XCTAssertEqual(row.stateLabel, "Queued")
    }

    func testRowPausedEnablement() {
        // .paused is the held-in-engine state (paused && !autoManaged —
        // LibTorrentTorrent.mapStatus). Start IS available (resume); Pause
        // is NOT (already paused AND already out of auto-manage — a no-op
        // sequence). Stop IS available TOO: Stop means "leave the engine"
        // (app-level removal), meaningful on a paused torrent — the old
        // rule disabled it when Stop meant "keep it down". Regression pin.
        let row = TorrentRow(id: "abc", name: "test1", progress: 0.5, state: .paused)
        XCTAssertTrue(row.startEnabled)
        XCTAssertTrue(row.stopEnabled,
                      "a paused torrent IS stoppable now — Stop is the "
                      + "app-level removal (2026-12-27 pause/stop fix)")
        XCTAssertFalse(row.pauseEnabled)
        XCTAssertFalse(row.forceStartEnabled,
                       ".paused is a USER hold (Pause's own sequence) — "
                       + "Start is the tool that resumes it; the queue "
                       + "limit is not what's holding it")
        XCTAssertFalse(row.moveToTopEnabled,
                       ".paused is a USER hold taken OUT of the queue "
                       + "manager's hands (Pause clears auto-manage first) "
                       + "— a hard-paused torrent has no wait-queue "
                       + "position to reorder; the move would be a no-op")
        XCTAssertEqual(row.stateLabel, "Paused")
    }

    func testRowStoppedEnablement() {
        // .stopped: the torrent is OUT of the engine's view. Start IS
        // available (the re-add path — .stopped is not isActive). Stop is
        // NOT (idempotent no-op — the button honestly disables). Pause is
        // NOT (no engine membership to pause).
        let row = TorrentRow(id: "abc", name: "test1", progress: 0.5, state: .stopped)
        XCTAssertTrue(row.startEnabled,
                      "Start on a stopped row is the re-add path")
        XCTAssertFalse(row.stopEnabled,
                       "Stop on a stopped row is a no-op — disabled")
        XCTAssertFalse(row.pauseEnabled,
                       "a stopped torrent has no engine membership to pause")
        XCTAssertFalse(row.forceStartEnabled,
                       "a stopped torrent has no engine membership to "
                       + "force start — Start's re-add path is the way "
                       + "back, and it re-adds with resume() only (it does "
                       + "not re-force-start)")
        XCTAssertFalse(row.moveToTopEnabled,
                       "a stopped torrent has no engine membership and no "
                       + "queue position — the move would be a no-op")
        XCTAssertEqual(row.stateLabel, "Stopped")
    }

    func testRowActiveStateEnablement() {
        let row = TorrentRow(id: "abc", name: "test1", progress: 0.4242, state: .downloading)
        XCTAssertFalse(row.startEnabled)
        XCTAssertTrue(row.stopEnabled)
        XCTAssertTrue(row.pauseEnabled)
        XCTAssertFalse(row.forceStartEnabled,
                       "an active torrent is already running — nothing "
                       + "to force")
        XCTAssertFalse(row.moveToTopEnabled,
                       "an active torrent holds a slot — reordering the "
                       + "wait queue cannot help it")
        XCTAssertEqual(row.stateLabel, "Downloading")
    }

    func testRowProgressTextWiringAtNonTrivialValue() {
        // Progress 0.0 cannot distinguish correct wiring from a mutation
        // that ignores or double-scales progress.
        let row = TorrentRow(id: "abc", name: "test1", progress: 0.4242, state: .downloading)
        XCTAssertEqual(row.progressText, "42.4%")
    }

    func testRowDisplayNameWiring() {
        let empty = TorrentRow(id: "abc", name: "", progress: 0.0, state: nil)
        XCTAssertEqual(empty.displayName, "Fetching metadata…")
        let named = TorrentRow(id: "abc", name: "alpine.iso", progress: 0.0, state: nil)
        XCTAssertEqual(named.displayName, "alpine.iso")
    }

    // MARK: speedText

    func testSpeedTextZeroAndByteRange() {
        // ZERO is a REAL value ("0 B/s"), not the unknown placeholder —
        // the decided format. Below 1 KB: whole bytes, no decimal.
        XCTAssertEqual(RowPresentation.speedText(0), "0 B/s")
        XCTAssertEqual(RowPresentation.speedText(1), "1 B/s")
        XCTAssertEqual(RowPresentation.speedText(999), "999 B/s")
        // 1023 is the last whole-byte value; 1024 crosses into KB/s.
        XCTAssertEqual(RowPresentation.speedText(1023), "1023 B/s")
        // 1025 stays "1.0 KB/s" (1.00097... rounds to one decimal).
        XCTAssertEqual(RowPresentation.speedText(1025), "1.0 KB/s")
    }

    func testSpeedTextBinaryUnitLadder() {
        // BINARY (1024-based) units — the torrent-client convention. The
        // ladder probes pin each unit boundary; the true binary-vs-decimal
        // discriminator is the last probe (1_500_000, explained there).
        XCTAssertEqual(RowPresentation.speedText(1024), "1.0 KB/s")
        XCTAssertEqual(RowPresentation.speedText(1536), "1.5 KB/s")
        XCTAssertEqual(RowPresentation.speedText(1024 * 1024), "1.0 MB/s")
        XCTAssertEqual(RowPresentation.speedText(1536 * 1024), "1.5 MB/s")
        XCTAssertEqual(RowPresentation.speedText(1024 * 1024 * 1024), "1.0 GB/s")
        XCTAssertEqual(RowPresentation.speedText(1024 * 1024 * 1024 * 1024), "1.0 TB/s")
        // The binary-vs-decimal discriminator: 1500000 B/s is 1464.84 KB/s
        // -> 1.43 MB/s -> "1.4 MB/s" binary; a decimal formatter yields
        // "1.5 MB/s". Fails a unit-base mutation HERE.
        XCTAssertEqual(RowPresentation.speedText(1_500_000), "1.4 MB/s")
    }

    func testSpeedTextRoundsToOneDecimal() {
        // 1600 B/s = 1.5625 KiB/s -> "1.6 KB/s" (rounds, does not
        // truncate — a truncating formatter yields "1.5").
        XCTAssertEqual(RowPresentation.speedText(1600), "1.6 KB/s")
        // 1024 + 512 = 1.5 KiB/s exactly.
        XCTAssertEqual(RowPresentation.speedText(1536), "1.5 KB/s")
    }

    func testSpeedTextClampsNegatives() {
        // Rates are engine facts (never negative in practice); the
        // formatter is TOTAL — negative input clamps to the zero state.
        XCTAssertEqual(RowPresentation.speedText(-1), "0 B/s")
        XCTAssertEqual(RowPresentation.speedText(-1_500_000), "0 B/s")
    }

    func testSpeedTextIntMaxStaysInTB() {
        // Totality at the top of the range: Double(Int.max) / 1024^4 is
        // exactly 2^23 = 8388608.0, and the unit ladder STOPS at TB/s —
        // no overflow, no array overrun. Dropping the `unitIndex <
        // units.count - 1` guard indexes past the units array's end
        // (crash), so this test fails the mutation rather than hanging.
        XCTAssertEqual(RowPresentation.speedText(Int.max), "8388608.0 TB/s")
    }

    func testSpeedTextIsPinnedASCII() {
        // ASCII decimal point, no locale comma — same discipline as
        // progressText.
        let text = RowPresentation.speedText(1536)
        XCTAssertTrue(text.contains("."), "expected an ASCII decimal point in [\(text)]")
        XCTAssertFalse(text.contains(","), "unexpected comma decimal separator in [\(text)]")
        XCTAssertTrue(text.hasSuffix("KB/s"))
        // Positive control that de_DE really renders "1,5" here — speedText
        // must NOT match it. LIMITATION: full locale-independence can't be
        // proven in-process (Locale.current is fixed at process start), so
        // the en_US_POSIX pin itself is STRUCTURAL (the explicit `locale:`
        // argument); this ASCII check is its positive control.
        let deText = String(format: "%.1f",
                            locale: Locale(identifier: "de_DE"),
                            arguments: [1.5])
        XCTAssertEqual(deText, "1,5", "positive control: de_DE must use a comma")
        XCTAssertNotEqual(text, deText + " KB/s",
                          "speedText must not render in a comma-decimal locale")
    }

    // MARK: peerText

    func testPeerTextDecidedFormat() {
        // peerCount is ALL connected peers, seedCount the seeding SUBSET.
        XCTAssertEqual(RowPresentation.peerText(seedCount: 3, peerCount: 12),
                       "Peers 12 (3 seeds)")
        // Zero states render the real zeros — the em dash is reserved for
        // the unknown state.
        XCTAssertEqual(RowPresentation.peerText(seedCount: 0, peerCount: 0),
                       "Peers 0 (0 seeds)")
        XCTAssertEqual(RowPresentation.peerText(seedCount: 5, peerCount: 5),
                       "Peers 5 (5 seeds)")
    }

    func testPeerTextClampsNegatives() {
        // Defensive totality, same rule as speedText.
        XCTAssertEqual(RowPresentation.peerText(seedCount: -1, peerCount: -1),
                       "Peers 0 (0 seeds)")
    }

    func testPeerTextInconsistentDataRendersHonestly() {
        // seedCount > peerCount can't come from the engine, but the
        // formatter renders the inconsistency AS REPORTED rather than
        // clamping — clamping would fabricate a fact the engine didn't
        // report.
        XCTAssertEqual(RowPresentation.peerText(seedCount: 5, peerCount: 3),
                       "Peers 3 (5 seeds)")
    }

    // MARK: unknownStateText pinned verbatim

    func testUnknownStateTextPinnedVerbatim() {
        // Em dash U+2014 — two ASCII hyphens would be a different string
        // (same discipline as fetchingMetadataName's ellipsis pin).
        XCTAssertEqual(RowPresentation.unknownStateText, "—")
        XCTAssertEqual(RowPresentation.unknownStateText.count, 1)
    }

    // MARK: TorrentRow wiring — status text, speeds, peers

    func testRowStatusTextWiring() {
        let fresh = TorrentRow(id: "abc", name: "", progress: 0.0, state: nil)
        XCTAssertEqual(fresh.statusText, "—")
        let seeding = TorrentRow(id: "abc", name: "test1", progress: 1.0, state: .seeding)
        XCTAssertEqual(seeding.statusText, "Seeding")
    }

    func testRowSpeedAndPeerWiring() {
        // A swap of downloadRate/uploadRate (or of seedCount/peerCount
        // inside peerText) fails these assertions.
        let row = TorrentRow(
            id: "abc", name: "test1", progress: 0.4242, state: .downloading,
            downloadRate: 1536, uploadRate: 1024 * 1024,
            peerCount: 12, seedCount: 3)
        XCTAssertEqual(row.downSpeedText, "↓ 1.5 KB/s")
        XCTAssertEqual(row.upSpeedText, "↑ 1.0 MB/s")
        XCTAssertEqual(row.peerSeedText, "Peers 12 (3 seeds)")
    }

    func testRowFreshDefaultsAreHonestZeros() {
        // The row model doesn't distinguish "engine says 0" from "not
        // polled yet" — documented decision; a fresh row renders honest
        // zeros, not the unknown placeholder.
        let fresh = TorrentRow(id: "abc", name: "", progress: 0.0, state: nil)
        XCTAssertEqual(fresh.downSpeedText, "↓ 0 B/s")
        XCTAssertEqual(fresh.upSpeedText, "↑ 0 B/s")
        XCTAssertEqual(fresh.peerSeedText, "Peers 0 (0 seeds)")
    }
}
