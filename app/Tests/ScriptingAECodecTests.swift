import XCTest
@testable import LittleTorrent

// XCTest migration task, 2026-12-24: the ScriptingAECodec is PURE descriptor
// plumbing (piece 4b, D6) — decode synthesizes real NSAppleEventDescriptors
// (Foundation, headless) and asserts the command mapping; encode asserts the
// 'rslt'/'rval'/'rerr' reply envelope byte-for-byte. No engine, no view
// model, no handler bridge (the bridge's sync pumping stays integration-side
// in the LT_SELFTEST `scriptingeA` scenario). The AE codes are D4's — 4c's
// sdef must match them, so these tests pin the codes the sdef will declare.

final class ScriptingAECodecTests: XCTestCase {

    // MARK: Synthesis helper

    /// A real AE for the given class/id, with an optional keyDirectObject
    /// string parameter — the same Foundation synthesis the selftest uses.
    private func makeEvent(eventClass: UInt32 = ScriptingAE.eventClass,
                           eventID: UInt32,
                           param: String? = nil) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: eventClass, eventID: eventID,
            targetDescriptor: nil, returnID: -1 /* kAutoGenerateReturnID */,
            transactionID: 0 /* kAnyTransactionID */)
        if let param {
            event.setParam(NSAppleEventDescriptor(string: param),
                           forKeyword: keyDirectObject)
        }
        return event
    }

    /// The reply event a handler would encode into (direct object present,
    /// not typeNull — the codec's caller has already checked wantsReply).
    private func makeReply(eventID: UInt32 = ScriptingAE.list) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor.appleEvent(
            withEventClass: ScriptingAE.eventClass, eventID: eventID,
            targetDescriptor: nil, returnID: -1, transactionID: 0)
    }

    // MARK: Decode — command mapping

    func testDecodeVoidCommands() throws {
        XCTAssertEqual(try ScriptingAECodec.decode(makeEvent(eventID: ScriptingAE.list)), .list)
        XCTAssertEqual(try ScriptingAECodec.decode(makeEvent(eventID: ScriptingAE.count)), .count)
    }

    func testDecodeParameterizedCommands() throws {
        XCTAssertEqual(
            try ScriptingAECodec.decode(makeEvent(eventID: ScriptingAE.addTorrentFile, param: "/tmp/x.torrent")),
            .addTorrentFile(path: "/tmp/x.torrent"))
        XCTAssertEqual(
            try ScriptingAECodec.decode(makeEvent(eventID: ScriptingAE.addMagnet, param: "magnet:?xt=urn:btih:abc")),
            .addMagnet(link: "magnet:?xt=urn:btih:abc"))
        XCTAssertEqual(
            try ScriptingAECodec.decode(makeEvent(eventID: ScriptingAE.start, param: "id1")),
            .start(id: "id1"))
        XCTAssertEqual(
            try ScriptingAECodec.decode(makeEvent(eventID: ScriptingAE.stop, param: "id2")),
            .stop(id: "id2"))
        XCTAssertEqual(
            try ScriptingAECodec.decode(makeEvent(eventID: ScriptingAE.remove, param: "id3")),
            .remove(id: "id3"))
        XCTAssertEqual(
            try ScriptingAECodec.decode(makeEvent(eventID: ScriptingAE.removeAndDeleteFiles, param: "id4")),
            .removeAndDeleteFiles(id: "id4"))
    }

    func testDecodeWrongEventClassThrows() {
        // A foreign event class is rejected with the class it carried.
        XCTAssertThrowsError(
            try ScriptingAECodec.decode(makeEvent(eventClass: 0x12345678, eventID: ScriptingAE.list))
        ) { error in
            guard case ScriptingAEError.wrongEventClass(let got) = error else {
                XCTFail("expected wrongEventClass, got \(error)")
                return
            }
            XCTAssertEqual(got, 0x12345678)
        }
    }

    func testDecodeUnknownEventIDThrows() {
        // Right class, unknown id — rejected with the id it carried.
        XCTAssertThrowsError(
            try ScriptingAECodec.decode(makeEvent(eventID: 0xDEADBEEF))
        ) { error in
            guard case ScriptingAEError.unknownEventID(let got) = error else {
                XCTFail("expected unknownEventID, got \(error)")
                return
            }
            XCTAssertEqual(got, 0xDEADBEEF)
        }
    }

    func testDecodeMissingParameterThrows() {
        // Every parameterized command requires keyDirectObject; absent ->
        // missingParameter naming the keyword.
        let parameterized: [UInt32] = [
            ScriptingAE.addTorrentFile, ScriptingAE.addMagnet,
            ScriptingAE.start, ScriptingAE.stop,
            ScriptingAE.remove, ScriptingAE.removeAndDeleteFiles,
        ]
        XCTAssertEqual(parameterized.count, 6)
        for eventID in parameterized {
            XCTAssertThrowsError(
                try ScriptingAECodec.decode(makeEvent(eventID: eventID))
            ) { error in
                guard case ScriptingAEError.missingParameter(let keyword) = error else {
                    XCTFail("event \(String(eventID, radix: 16)): expected missingParameter, got \(error)")
                    return
                }
                XCTAssertEqual(keyword, "keyDirectObject")
            }
        }
    }

    func testDecodeEmptyParameterThrows() {
        // An EMPTY keyDirectObject string is "missing" — the codec rejects
        // it rather than executing a command with an empty id/path/link.
        XCTAssertThrowsError(
            try ScriptingAECodec.decode(makeEvent(eventID: ScriptingAE.start, param: ""))
        ) { error in
            guard case ScriptingAEError.missingParameter(let keyword) = error else {
                XCTFail("expected missingParameter, got \(error)")
                return
            }
            XCTAssertEqual(keyword, "keyDirectObject")
        }
    }

    // MARK: Encode — the reply envelope

    func testEncodeListEnvelope() throws {
        let records = [
            ScriptingTorrentRecord(row: TorrentRow(
                id: "id1", name: "test1", progress: 0.4242, state: .downloading)),
            ScriptingTorrentRecord(row: TorrentRow(
                id: "id2", name: "", progress: 0.0, state: nil)),
        ]
        let reply = makeReply()
        ScriptingAECodec.encode(.list(records), into: reply)

        guard let envelope = reply.paramDescriptor(forKeyword: keyDirectObject) else {
            XCTFail("reply carries no direct-object envelope")
            return
        }
        XCTAssertEqual(envelope.forKeyword(ScriptingAE.statusKeyword)?.stringValue, "ok")
        guard let value = envelope.forKeyword(ScriptingAE.valueKeyword) else {
            XCTFail("ok list reply carries no 'rval'")
            return
        }
        XCTAssertEqual(value.descriptorType, typeAEList)
        XCTAssertEqual(value.numberOfItems, 2)

        // AE lists are ONE-BASED; add order preserved (record 1 first).
        let first = value.atIndex(1)
        XCTAssertEqual(first?.forKeyword(ScriptingAE.idKeyword)?.stringValue, "id1")
        XCTAssertEqual(first?.forKeyword(ScriptingAE.nameKeyword)?.stringValue, "test1")
        XCTAssertEqual(first?.forKeyword(ScriptingAE.progressKeyword)?.stringValue, "42.4%")
        XCTAssertEqual(first?.forKeyword(ScriptingAE.stateKeyword)?.stringValue, "Downloading")
        XCTAssertEqual(first?.forKeyword(ScriptingAE.startEnabledKeyword)?.booleanValue, false)
        XCTAssertEqual(first?.forKeyword(ScriptingAE.stopEnabledKeyword)?.booleanValue, true)

        let second = value.atIndex(2)
        XCTAssertEqual(second?.forKeyword(ScriptingAE.idKeyword)?.stringValue, "id2")
        XCTAssertEqual(second?.forKeyword(ScriptingAE.nameKeyword)?.stringValue, "Fetching metadata…")
        // nil stateLabel -> the 'stat' keyword is ABSENT, not an empty string.
        XCTAssertNil(second?.forKeyword(ScriptingAE.stateKeyword))
        XCTAssertEqual(second?.forKeyword(ScriptingAE.startEnabledKeyword)?.booleanValue, false)
        XCTAssertEqual(second?.forKeyword(ScriptingAE.stopEnabledKeyword)?.booleanValue, false)

        // Success carries no error keyword.
        XCTAssertNil(envelope.forKeyword(ScriptingAE.errorKeyword))
    }

    func testEncodeCountEnvelope() {
        let reply = makeReply(eventID: ScriptingAE.count)
        ScriptingAECodec.encode(.count(3), into: reply)
        guard let envelope = reply.paramDescriptor(forKeyword: keyDirectObject) else {
            XCTFail("no envelope"); return
        }
        XCTAssertEqual(envelope.forKeyword(ScriptingAE.statusKeyword)?.stringValue, "ok")
        XCTAssertEqual(envelope.forKeyword(ScriptingAE.valueKeyword)?.int32Value, 3)

        // Zero is a real count, not an absence.
        let zeroReply = makeReply(eventID: ScriptingAE.count)
        ScriptingAECodec.encode(.count(0), into: zeroReply)
        let zeroEnvelope = zeroReply.paramDescriptor(forKeyword: keyDirectObject)
        XCTAssertNotNil(zeroEnvelope?.forKeyword(ScriptingAE.valueKeyword))
        XCTAssertEqual(zeroEnvelope?.forKeyword(ScriptingAE.valueKeyword)?.int32Value, 0)
    }

    func testEncodeTorrentIDEnvelope() {
        let reply = makeReply(eventID: ScriptingAE.addMagnet)
        ScriptingAECodec.encode(.torrentID("f6a86eee64d65f3f970f22f64e584dfbf3a76d84"), into: reply)
        guard let envelope = reply.paramDescriptor(forKeyword: keyDirectObject) else {
            XCTFail("no envelope"); return
        }
        XCTAssertEqual(envelope.forKeyword(ScriptingAE.statusKeyword)?.stringValue, "ok")
        XCTAssertEqual(
            envelope.forKeyword(ScriptingAE.valueKeyword)?.stringValue,
            "f6a86eee64d65f3f970f22f64e584dfbf3a76d84")
        XCTAssertNil(envelope.forKeyword(ScriptingAE.errorKeyword))
    }

    func testEncodeVoidSuccessHasNoValue() {
        // The void mutations answer status-only: the 'rval' keyword's
        // ABSENCE is the void result (the envelope is self-describing).
        let reply = makeReply(eventID: ScriptingAE.remove)
        ScriptingAECodec.encode(.voidSuccess, into: reply)
        guard let envelope = reply.paramDescriptor(forKeyword: keyDirectObject) else {
            XCTFail("no envelope"); return
        }
        XCTAssertEqual(envelope.forKeyword(ScriptingAE.statusKeyword)?.stringValue, "ok")
        XCTAssertNil(envelope.forKeyword(ScriptingAE.valueKeyword))
        XCTAssertNil(envelope.forKeyword(ScriptingAE.errorKeyword))
    }

    func testEncodeFailureEnvelope() {
        let reply = makeReply(eventID: ScriptingAE.start)
        ScriptingAECodec.encode(.failure("The torrent 0123456789abcdef0123456789abcdef01234567 is not in the session"), into: reply)
        guard let envelope = reply.paramDescriptor(forKeyword: keyDirectObject) else {
            XCTFail("no envelope"); return
        }
        XCTAssertEqual(envelope.forKeyword(ScriptingAE.statusKeyword)?.stringValue, "error")
        XCTAssertEqual(
            envelope.forKeyword(ScriptingAE.errorKeyword)?.stringValue,
            "The torrent 0123456789abcdef0123456789abcdef01234567 is not in the session")
        // An error carries no value — 'rval' absent.
        XCTAssertNil(envelope.forKeyword(ScriptingAE.valueKeyword))
    }

    // MARK: The D4 codes themselves (4c's sdef must match these)

    func testSuiteCodesMatchTheDeclaredFourCharCodes() {
        // Pinned as hex-with-comment in ScriptingAE; these are the big-endian
        // bytes of the four-character codes 4c's sdef declares. A typo here
        // is "command not understood" at 4d — caught here, headlessly.
        func fourcc(_ s: String) -> UInt32 {
            var result: UInt32 = 0
            for byte in s.utf8 { result = (result << 8) | UInt32(byte) }
            return result
        }
        XCTAssertEqual(ScriptingAE.eventClass, fourcc("LTor"))
        XCTAssertEqual(ScriptingAE.list, fourcc("lslt"))
        XCTAssertEqual(ScriptingAE.count, fourcc("cntt"))
        XCTAssertEqual(ScriptingAE.addTorrentFile, fourcc("addf"))
        XCTAssertEqual(ScriptingAE.addMagnet, fourcc("addm"))
        XCTAssertEqual(ScriptingAE.start, fourcc("strt"))
        XCTAssertEqual(ScriptingAE.stop, fourcc("stpp"))
        XCTAssertEqual(ScriptingAE.remove, fourcc("rmov"))
        XCTAssertEqual(ScriptingAE.removeAndDeleteFiles, fourcc("rmdf"))
        XCTAssertEqual(ScriptingAE.statusKeyword, fourcc("rslt"))
        XCTAssertEqual(ScriptingAE.valueKeyword, fourcc("rval"))
        XCTAssertEqual(ScriptingAE.errorKeyword, fourcc("rerr"))
        XCTAssertEqual(ScriptingAE.idKeyword, fourcc("tid "))
        XCTAssertEqual(ScriptingAE.nameKeyword, fourcc("name"))
        XCTAssertEqual(ScriptingAE.progressKeyword, fourcc("prog"))
        XCTAssertEqual(ScriptingAE.stateKeyword, fourcc("stat"))
        XCTAssertEqual(ScriptingAE.startEnabledKeyword, fourcc("sten"))
        XCTAssertEqual(ScriptingAE.stopEnabledKeyword, fourcc("spen"))
    }
}