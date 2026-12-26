import XCTest
@testable import LittleTorrent

// XCTest migration task, 2026-12-24: the scripting executor's pure error
// paths and mapping (piece 4a, D6) plus the handler's synchronous failure
// and typeNull contract (piece 4b, A1/D6) — driven against the in-memory
// FakeEngine, with real synthesized NSAppleEventDescriptors where the AE
// path is under test. The integration-style checks that drive the REAL
// LibTorrentEngine through the same surface stay in the LT_SELFTEST
// `scriptingeA` scenario (the 2026-12-26 trim retired the standalone
// `scripting` scenario — its real-engine legs live in `scriptingeA`, a
// superset).
//
// The handler's sync BRIDGE (main-run-loop pumping over a real session) is
// deliberately NOT unit-tested here — that is integration behavior; the
// unit surface is the codec (ScriptingAECodecTests), the executor's own
// error paths, and the handler's synchronous decode-failure/typeNull
// contract, which need no main-actor progress.

final class ScriptingCommandsTests: XCTestCase {

    private let savePath = URL(fileURLWithPath: "/tmp/lt-xctest-scripting")

    private func makeCommands(engine: FakeEngine) async -> (ScriptingCommands, TorrentListViewModel) {
        let vm = await TorrentListViewModel(engine: engine, savePath: savePath)
        return (ScriptingCommands(viewModel: vm), vm)
    }

    // MARK: add torrent file — the executor's own error paths

    func testAddMissingFileThrowsFileNotFound() async {
        let (commands, vm) = await makeCommands(engine: FakeEngine())
        let missingPath = "/tmp/lt-xctest-does-not-exist-\(UUID().uuidString).torrent"
        do {
            _ = try await commands.add(torrentFileAtPath: missingPath)
            XCTFail("add of a missing path did not throw")
        } catch let error as ScriptingError {
            guard case .fileNotFound(let threwPath) = error else {
                XCTFail("wrong ScriptingError case: \(error)")
                return
            }
            // The scripting layer's OWN error, carrying the path it was
            // addressed with (the unit form of the retired `scripting`
            // scenario's file-error positive control; that scenario's real
            // -engine legs survive in `scriptingeA`).
            XCTAssertEqual(threwPath, missingPath)
        } catch {
            XCTFail("wrong error type: \(error)")
        }
        let rows = await vm.rows
        XCTAssertTrue(rows.isEmpty, "a failed add must create no row")
    }

    func testAddDirectoryPathThrowsFileNotFound() async throws {
        // A directory is "not a readable file at the given path" — the
        // executor's isDirectory guard rejects it as fileNotFound.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let (commands, _) = await makeCommands(engine: FakeEngine())
        do {
            _ = try await commands.add(torrentFileAtPath: tempDir.path)
            XCTFail("add of a directory did not throw")
        } catch let error as ScriptingError {
            guard case .fileNotFound(let threwPath) = error else {
                XCTFail("wrong ScriptingError case: \(error)")
                return
            }
            XCTAssertEqual(threwPath, tempDir.path)
        } catch {
            XCTFail("wrong error type: \(error)")
        }
    }

    func testAddFileReadsContentsAndAddsThroughViewModel() async throws {
        // The executor reads the file's Data and passes it to the view model
        // untouched — the session receives exactly the file's bytes.
        let engine = FakeEngine()
        let (commands, vm) = await makeCommands(engine: engine)
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-fixture-\(UUID().uuidString).torrent")
        let bytes = Data("fake-torrent-bytes".utf8)
        try bytes.write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let id = try await commands.add(torrentFileAtPath: tempFile.path)
        XCTAssertEqual(engine.addedData, [bytes])
        let records = await commands.list()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.id, id)
        let rows = await vm.rows
        XCTAssertEqual(rows.count, 1)
    }

    // MARK: list/count — presentation mapping through the executor

    func testListMapsRowPresentationValues() async throws {
        // The freshly-added row (empty name, nil state) maps to the B2
        // presentation values: metadata fallback name, 0.0%, nil state
        // label, no enablement — the record carries presentation, never
        // raw facts.
        let (commands, _) = await makeCommands(engine: FakeEngine())
        _ = try await commands.addMagnet(link: "magnet:?xt=urn:btih:abc123&dn=alpine.iso")
        let records = await commands.list()
        XCTAssertEqual(records.count, 1)
        let record = records.first
        XCTAssertEqual(record?.displayName, "Fetching metadata…")
        XCTAssertEqual(record?.progressText, "0.0%")
        XCTAssertNil(record?.stateLabel)
        XCTAssertEqual(record?.startEnabled, false)
        XCTAssertEqual(record?.stopEnabled, false)

        let count = await commands.count()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(count, records.count)
    }

    // MARK: Mutation commands — guards and flag pass-through

    func testUnknownIDCommandsSurfaceViewModelGuard() async {
        // start/stop with an id the session does not know surface
        // TorrentListError.unknownTorrent carrying that id — the view
        // model's guard fires BEFORE any engine op (deterministic, no
        // polling). The unit form of the retired `scripting` scenario's
        // unknown-id-throws check (`scriptingeA`'s unknown-id-error check
        // covers it through the real AE path).
        let (commands, _) = await makeCommands(engine: FakeEngine())
        let bogusID: TorrentID = "0123456789abcdef0123456789abcdef01234567"
        do {
            try await commands.start(id: bogusID)
            XCTFail("start(bogus) did not throw")
        } catch let error as TorrentListError {
            guard case .unknownTorrent(let threwID) = error else {
                XCTFail("wrong TorrentListError case: \(error)")
                return
            }
            XCTAssertEqual(threwID, bogusID)
        } catch {
            XCTFail("wrong error type: \(error)")
        }
        do {
            try await commands.stop(id: bogusID)
            XCTFail("stop(bogus) did not throw")
        } catch let error as TorrentListError {
            guard case .unknownTorrent(let threwID) = error else {
                XCTFail("wrong TorrentListError case: \(error)")
                return
            }
            XCTAssertEqual(threwID, bogusID)
        } catch {
            XCTFail("wrong error type: \(error)")
        }
    }

    func testRemoveCommandsPassTheDeleteFilesFlag() async throws {
        // `remove` passes deleteFiles: false; `removeAndDeleteFiles` passes
        // true — the executor only passes the flag through (D4's semantics
        // live in the engine). Two distinct ids: the first remove drops the
        // torrent from the session, the second must not depend on it.
        let engine = FakeEngine()
        let (commands, _) = await makeCommands(engine: engine)
        let id1 = try await commands.addMagnet(link: "magnet:?xt=urn:btih:aaa")
        let id2 = try await commands.addMagnet(link: "magnet:?xt=urn:btih:bbb")

        try await commands.remove(id: id1)
        try await commands.removeAndDeleteFiles(id: id2)

        XCTAssertEqual(engine.removals.count, 2)
        XCTAssertEqual(engine.removals[0].0, id1)
        XCTAssertEqual(engine.removals[0].1, false)
        XCTAssertEqual(engine.removals[1].0, id2)
        XCTAssertEqual(engine.removals[1].1, true)
    }
}

// MARK: - Handler: synchronous contract only

final class ScriptingEventHandlerTests: XCTestCase {

    private let savePath = URL(fileURLWithPath: "/tmp/lt-xctest-handler")

    private func makeHandler(engine: FakeEngine) async -> ScriptingEventHandler {
        let vm = await TorrentListViewModel(engine: engine, savePath: savePath)
        return ScriptingEventHandler(commands: ScriptingCommands(viewModel: vm))
    }

    private func makeEvent(eventClass: UInt32, eventID: UInt32, param: String? = nil)
        -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: eventClass, eventID: eventID,
            targetDescriptor: nil, returnID: -1, transactionID: 0)
        if let param {
            event.setParam(NSAppleEventDescriptor(string: param),
                           forKeyword: keyDirectObject)
        }
        return event
    }

    private func makeReply(eventID: UInt32 = ScriptingAE.list) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor.appleEvent(
            withEventClass: ScriptingAE.eventClass, eventID: eventID,
            targetDescriptor: nil, returnID: -1, transactionID: 0)
    }

    func testWrongEventClassYieldsErrorEnvelopeWithoutMainActorWork() async {
        // A foreign-class event fails at DECODE — before the sync bridge's
        // Task is ever created — so the handler answers synchronously with
        // the 'rslt'=="error" envelope. The handler never throws into the AE
        // manager (its contract), and no session work happened.
        let engine = FakeEngine()
        let handler = await makeHandler(engine: engine)
        let event = makeEvent(eventClass: 0x12345678, eventID: ScriptingAE.list)
        let reply = makeReply()
        handler.handleAppleEvent(event, withReplyEvent: reply)

        guard let envelope = reply.paramDescriptor(forKeyword: keyDirectObject) else {
            XCTFail("no envelope encoded"); return
        }
        XCTAssertEqual(envelope.forKeyword(ScriptingAE.statusKeyword)?.stringValue, "error")
        let message = envelope.forKeyword(ScriptingAE.errorKeyword)?.stringValue ?? ""
        XCTAssertTrue(message.contains("cannot decode"),
                      "expected a decode-failure message, got [\(message)]")
    }

    func testTypeNullReplyIsNotTouchedButCommandStillRuns() async {
        // A1: a typeNull reply descriptor means the sender requested no
        // reply and must not be touched — but the command STILL executes
        // (side effects are the point). The reply stays typeNull; the
        // session gains the row.
        let engine = FakeEngine()
        let vm = await TorrentListViewModel(engine: engine, savePath: savePath)
        let handler = ScriptingEventHandler(commands: ScriptingCommands(viewModel: vm))
        let event = makeEvent(
            eventClass: ScriptingAE.eventClass, eventID: ScriptingAE.addMagnet,
            param: "magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84&dn=alpine.iso")
        // The SDK's descriptor initializer takes (descriptorType, data) and
        // is failable; typeNull with no data is the "sender wants no reply"
        // descriptor. The descriptorType assertion below guards the
        // construction: if it were not typeNull, the test fails, not passes
        // vacuously.
        guard let reply = NSAppleEventDescriptor(descriptorType: typeNull, data: nil) else {
            XCTFail("could not construct a typeNull descriptor")
            return
        }
        XCTAssertEqual(reply.descriptorType, typeNull)

        handler.handleAppleEvent(event, withReplyEvent: reply)

        XCTAssertEqual(reply.descriptorType, typeNull,
                       "a typeNull reply must not be touched")
        let rows = await vm.rows
        XCTAssertEqual(rows.count, 1, "the command must still execute (side effects are the point)")
        XCTAssertEqual(engine.addedLinks.count, 1)
    }
}