import XCTest
@testable import LittleTorrent

// The row -> scripting record mapping is pure logic — the single point
// where a view-model row's derived presentation fields become the AE list
// record, so the AE output can never drift from what the UI shows.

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
        XCTAssertFalse(record.startEnabled)
        XCTAssertTrue(record.stopEnabled)
    }

    func testMappingFromFreshRow() {
        // A just-added row has no status facts until a refresh fills them
        // in; the record must carry the presentation values of that raw
        // state, not "" / nil leaks.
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
        // Queued: Start available, and Stop too — the engine still holds
        // the torrent.
        let row = TorrentRow(id: "abc", name: "test1", progress: 0.0, state: .queued)
        let record = ScriptingTorrentRecord(row: row)
        XCTAssertEqual(record.stateLabel, "Queued")
        XCTAssertTrue(record.startEnabled)
        XCTAssertTrue(record.stopEnabled)
    }

    func testMappingFromStoppedRow() {
        let row = TorrentRow(id: "abc", name: "test1", progress: 0.5, state: .stopped)
        let record = ScriptingTorrentRecord(row: row)
        XCTAssertEqual(record.stateLabel, "Stopped")
        XCTAssertTrue(record.startEnabled,
                      "Start on a stopped row is the re-add path")
        XCTAssertFalse(record.stopEnabled,
                       "Stop on a stopped row is a no-op — disabled")
    }

    func testMappingUsesRowDisplayNameNotRawName() {
        // Built from row.name directly, a fresh row's record would carry
        // ""; the mapping goes through the derived displayName instead.
        let row = TorrentRow(id: "abc", name: "", progress: 0.5, state: nil)
        let record = ScriptingTorrentRecord(row: row)
        XCTAssertNotEqual(record.displayName, "")
        XCTAssertEqual(record.displayName, "Fetching metadata…")
        XCTAssertEqual(record.progressText, "50.0%")
    }
}