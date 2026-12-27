import XCTest
@testable import LittleTorrent

// XCTest migration task, 2026-12-24: the ScriptingTorrentRecord mapping
// (`init(row:)`) is PURE logic — the single point where a view-model row's
// derived presentation fields become the scripting list record (B2: the AE
// output must match what the UI shows, so AE output cannot drift from the
// UI). No engine involved; asserted against hand-built rows.

final class ScriptingTorrentRecordTests: XCTestCase {

    func testMappingFromPopulatedRow() {
        let row = TorrentRow(
            id: "f6a86eee64d65f3f970f22f64e584dfbf3a76d84",
            name: "test1", progress: 0.4242, state: .downloading)
        let record = ScriptingTorrentRecord(row: row)
        XCTAssertEqual(record.id, "f6a86eee64d65f3f970f22f64e584dfbf3a76d84")
        XCTAssertEqual(record.displayName, "test1")
        XCTAssertEqual(record.progressText, "42.4%")
        XCTAssertEqual(record.stateLabel, "Downloading")
        // .downloading is active -> Start not available, Stop is.
        XCTAssertFalse(record.startEnabled)
        XCTAssertTrue(record.stopEnabled)
    }

    func testMappingFromFreshRow() {
        // The add-just-succeeded row: empty name, nil state (B2 — a row
        // created by a successful add has no status facts until a refresh
        // fills them in). The record must carry the PRESENTATION values of
        // that raw state: metadata fallback name, 0.0%, nil state label,
        // no enablement — not raw "" / nil leaks.
        let row = TorrentRow(id: "abc", name: "", progress: 0.0, state: nil)
        let record = ScriptingTorrentRecord(row: row)
        XCTAssertEqual(record.id, "abc")
        XCTAssertEqual(record.displayName, "Fetching metadata…")
        XCTAssertEqual(record.progressText, "0.0%")
        XCTAssertNil(record.stateLabel)
        XCTAssertFalse(record.startEnabled)
        XCTAssertFalse(record.stopEnabled)
    }

    func testMappingFromQueuedRow() {
        // Decision 7's fresh-torrent fact: .queued -> "Queued", Start
        // available. Stop IS available too (the engine holds it) — the AE
        // record must carry the same enablement the UI shows (B2: no
        // AE/UI drift).
        let row = TorrentRow(id: "abc", name: "test1", progress: 0.0, state: .queued)
        let record = ScriptingTorrentRecord(row: row)
        XCTAssertEqual(record.stateLabel, "Queued")
        XCTAssertTrue(record.startEnabled)
        XCTAssertTrue(record.stopEnabled)
    }

    func testMappingFromStoppedRow() {
        // The 2026-12-27 pause/stop fix: a STOPPED row maps to "Stopped"
        // with Start available (the re-add path) and Stop NOT available (the
        // view model's idempotent no-op) — the AE record must carry the
        // same enablement the UI shows (B2: no AE/UI drift).
        let row = TorrentRow(id: "abc", name: "test1", progress: 0.5, state: .stopped)
        let record = ScriptingTorrentRecord(row: row)
        XCTAssertEqual(record.stateLabel, "Stopped")
        XCTAssertTrue(record.startEnabled,
                      "Start on a stopped row is the re-add path")
        XCTAssertFalse(record.stopEnabled,
                       "Stop on a stopped row is a no-op — disabled")
    }

    func testMappingUsesRowDisplayNameNotRawName() {
        // The mapping goes through the row's DERIVED displayName (the
        // fallback), never the raw name — a record built from row.name
        // directly would carry "" for a fresh row.
        let row = TorrentRow(id: "abc", name: "", progress: 0.5, state: nil)
        let record = ScriptingTorrentRecord(row: row)
        XCTAssertNotEqual(record.displayName, "")
        XCTAssertEqual(record.displayName, "Fetching metadata…")
        XCTAssertEqual(record.progressText, "50.0%")
    }
}