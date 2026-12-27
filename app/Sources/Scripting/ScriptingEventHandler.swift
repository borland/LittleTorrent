// LittleTorrent — app layer: Apple event handler plumbing (piece 4b, step 4).
//
// Boundary discipline (breakdown-4 Q1(a)/D1): this lives in
// app/Sources/Scripting/ and must NEVER name any bridge type — the
// boundary audit greps this directory for bridge names and must come back
// empty, comments included. The handler talks exclusively to the 4a
// executor (`ScriptingCommands`) over the injected view model, so it
// inherits every guarantee the executor has (the view model's stop
// ordering, the unknown-id guards, the presentation mapping).
//
// Design (breakdown-4 A1/D3/D4/D6):
//  - `ScriptingEventHandler` is an NSObject whose @objc method matches the
//    documented handler contract from the SDK header:
//    `- (void)handleAppleEvent:(NSAppleEventDescriptor *)event
//             withReplyEvent:(NSAppleEventDescriptor *)replyEvent`.
//    The reply event is never nil; a `typeNull` reply descriptor means the
//    sender requested no reply and must not be touched (the command still
//    executes — side effects are the point).
//  - Threading (A4/D3 — the likeliest failure point): AE handlers run
//    SYNCHRONOUSLY ON THE MAIN THREAD; the view model is @MainActor async.
//    The bridge pumps the CURRENT run loop while a Task awaits the
//    executor's result (precedent: SelfTest.waitForMainActorFlag). NEVER
//    DispatchSemaphore.wait() on the main thread — a semaphore-parked main
//    thread can never service main-actor delivery (2f). Re-entrancy during
//    a pump is tolerated (D3); commands are kept short and no locking
//    machinery is built for it — the one lock-guarded slot below is the
//    handoff mailbox, not a re-entrancy guard.
//  - Testability seam (D6): the @objc method IS the internal entry point —
//    the selftest synthesizes real NSAppleEventDescriptors and calls this
//    exact method, the same code path NSAppleEventManager invokes, so the
//    decode/execute/encode plumbing is provable headlessly.
//  - Codec (D4): a custom event suite. The FourCharCode codes below MUST
//    match the .sdef piece 4c declares — 4c's `sdef` CLI check catches
//    typos headlessly; a mismatched code shows up later as "command not
//    understood" and is diagnosed by re-reading both sides, not guessed.
//  - Reply envelope: the reply's direct object is a record with keyword
//    'rslt' ("ok"/"error"), optionally 'rval' (the command's value: an
//    AE list of per-torrent records for `list`, an int32 for `count`, a
//    string torrent id for the add commands, ABSENT for the void
//    mutations) and, on error, 'rerr' (the message). The standard AE
//    error attribute constants are not exposed by this SDK, so the suite
//    carries its own self-describing error shape — 4c's sdef describes
//    the record return, and 4d's positive control asserts on 'rslt'.

import Foundation

// MARK: - AE constants (decision D4 — 4c's sdef must declare these codes)

/// The scripting Apple-event suite: custom event class, one event id per
/// command (D2's surface), and the reply/record keywords. Codes are
/// written as hex with the four-character code in the comment; the hex is
/// the big-endian bytes of the code.
enum ScriptingAE {
    // Event class 'LTor' — the custom suite (D4).
    static let eventClass: UInt32 = 0x4C546F72

    // Command event ids, mirroring ScriptingCommand (D2).
    static let list: UInt32 = 0x6C736C74                 // 'lslt'
    static let count: UInt32 = 0x636E7474                // 'cntt'
    static let addTorrentFile: UInt32 = 0x61646466       // 'addf'
    static let addMagnet: UInt32 = 0x6164646D            // 'addm'
    static let start: UInt32 = 0x73747274                // 'strt'
    static let stop: UInt32 = 0x73747070                 // 'stpp'
    static let remove: UInt32 = 0x726D6F76               // 'rmov'
    static let removeAndDeleteFiles: UInt32 = 0x726D6466 // 'rmdf'

    // Reply envelope record keywords.
    static let statusKeyword: UInt32 = 0x72736C74        // 'rslt' — "ok" | "error"
    static let valueKeyword: UInt32 = 0x7276616C         // 'rval' — the value, absent for void
    static let errorKeyword: UInt32 = 0x72657272         // 'rerr' — message, error only

    // Per-torrent record keywords (the `list` value items).
    static let idKeyword: UInt32 = 0x74696420            // 'tid '
    static let nameKeyword: UInt32 = 0x6E616D65          // 'name'
    static let progressKeyword: UInt32 = 0x70726F67      // 'prog'
    static let stateKeyword: UInt32 = 0x73746174         // 'stat'
    static let startEnabledKeyword: UInt32 = 0x7374656E  // 'sten'
    static let stopEnabledKeyword: UInt32 = 0x7370656E   // 'spen'

    // Envelope status strings.
    static let statusOK = "ok"
    static let statusError = "error"
}

// MARK: - Codec

/// Codec failures. Never names an engine-implementation type (boundary
/// discipline) — these are the AE plumbing layer's own errors.
enum ScriptingAEError: Error {
    /// The event's class is not the suite's class.
    case wrongEventClass(UInt32)
    /// The event's id is not one of the suite's commands.
    case unknownEventID(UInt32)
    /// A command that requires a keyDirectObject parameter arrived without
    /// one (or with an empty/unreadable one).
    case missingParameter(String)
}

/// Decodes inbound Apple events into `ScriptingCommand`s and encodes
/// execution results into reply descriptors. Pure descriptor plumbing —
/// it never touches the view model or the engine itself; execution is the
/// handler's job (the split is what makes each layer mutation-attributable).
enum ScriptingAECodec {

    // MARK: Decode

    /// Decodes the event into a command. Throws `ScriptingAEError` for a
    /// wrong class, an unknown id, or a missing keyDirectObject parameter.
    static func decode(_ event: NSAppleEventDescriptor) throws -> ScriptingCommand {
        guard event.eventClass == ScriptingAE.eventClass else {
            throw ScriptingAEError.wrongEventClass(event.eventClass)
        }
        switch event.eventID {
        case ScriptingAE.list: return .list
        case ScriptingAE.count: return .count
        case ScriptingAE.addTorrentFile:
            return .addTorrentFile(path: try directObjectString(event))
        case ScriptingAE.addMagnet:
            return .addMagnet(link: try directObjectString(event))
        case ScriptingAE.start:
            return .start(id: try directObjectString(event))
        case ScriptingAE.stop:
            return .stop(id: try directObjectString(event))
        case ScriptingAE.remove:
            return .remove(id: try directObjectString(event))
        case ScriptingAE.removeAndDeleteFiles:
            return .removeAndDeleteFiles(id: try directObjectString(event))
        default:
            throw ScriptingAEError.unknownEventID(event.eventID)
        }
    }

    /// The keyDirectObject parameter as a non-empty string.
    private static func directObjectString(_ event: NSAppleEventDescriptor) throws -> String {
        guard let value = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              !value.isEmpty else {
            throw ScriptingAEError.missingParameter("keyDirectObject")
        }
        return value
    }

    // MARK: Encode

    /// Encodes the execution result into the reply event's direct object
    /// (the envelope documented in the file header). The caller has already
    /// checked that a reply is wanted.
    static func encode(_ result: ScriptingAEResult, into replyEvent: NSAppleEventDescriptor) {
        let envelope = NSAppleEventDescriptor.record()
        switch result {
        case .failure(let message):
            envelope.setDescriptor(NSAppleEventDescriptor(string: ScriptingAE.statusError),
                                   forKeyword: ScriptingAE.statusKeyword)
            envelope.setDescriptor(NSAppleEventDescriptor(string: message),
                                   forKeyword: ScriptingAE.errorKeyword)
        case .list(let records):
            envelope.setDescriptor(NSAppleEventDescriptor(string: ScriptingAE.statusOK),
                                   forKeyword: ScriptingAE.statusKeyword)
            let list = NSAppleEventDescriptor.list()
            for (offset, record) in records.enumerated() {
                // AE lists are one-based; insert(at:) appends at count+1.
                list.insert(recordDescriptor(for: record), at: offset + 1)
            }
            envelope.setDescriptor(list, forKeyword: ScriptingAE.valueKeyword)
        case .count(let value):
            envelope.setDescriptor(NSAppleEventDescriptor(string: ScriptingAE.statusOK),
                                   forKeyword: ScriptingAE.statusKeyword)
            envelope.setDescriptor(NSAppleEventDescriptor(int32: Int32(value)),
                                   forKeyword: ScriptingAE.valueKeyword)
        case .torrentID(let id):
            envelope.setDescriptor(NSAppleEventDescriptor(string: ScriptingAE.statusOK),
                                   forKeyword: ScriptingAE.statusKeyword)
            envelope.setDescriptor(NSAppleEventDescriptor(string: id),
                                   forKeyword: ScriptingAE.valueKeyword)
        case .voidSuccess:
            // Status only — the 'rval' keyword's absence is the void result.
            envelope.setDescriptor(NSAppleEventDescriptor(string: ScriptingAE.statusOK),
                                   forKeyword: ScriptingAE.statusKeyword)
        }
        replyEvent.setParam(envelope, forKeyword: keyDirectObject)
    }

    /// One torrent as a keyword record carrying the presentation values
    /// (B2) — the single encoding point, mirroring the executor's single
    /// record-construction point.
    private static func recordDescriptor(for record: ScriptingTorrentRecord)
        -> NSAppleEventDescriptor {
        let descriptor = NSAppleEventDescriptor.record()
        descriptor.setDescriptor(NSAppleEventDescriptor(string: record.id),
                                 forKeyword: ScriptingAE.idKeyword)
        descriptor.setDescriptor(NSAppleEventDescriptor(string: record.displayName),
                                 forKeyword: ScriptingAE.nameKeyword)
        descriptor.setDescriptor(NSAppleEventDescriptor(string: record.progressText),
                                 forKeyword: ScriptingAE.progressKeyword)
        if let stateLabel = record.stateLabel {
            descriptor.setDescriptor(NSAppleEventDescriptor(string: stateLabel),
                                     forKeyword: ScriptingAE.stateKeyword)
        }
        descriptor.setDescriptor(NSAppleEventDescriptor(boolean: record.startEnabled),
                                 forKeyword: ScriptingAE.startEnabledKeyword)
        descriptor.setDescriptor(NSAppleEventDescriptor(boolean: record.stopEnabled),
                                 forKeyword: ScriptingAE.stopEnabledKeyword)
        return descriptor
    }
}

// MARK: - Result

/// The outcome of one decoded command, in AE-plumbing terms. Value type:
/// the handler hands it across the synchronous bridge and the codec turns
/// it into descriptors afterwards.
enum ScriptingAEResult {
    case list([ScriptingTorrentRecord])
    case count(Int)
    case torrentID(TorrentID)
    case voidSuccess
    /// The command threw (executor error, view-model guard, ...). The
    /// message is rendered by Swift's description — it never names an
    /// engine-implementation type because the throwing layers don't.
    case failure(String)
}

// MARK: - Handler

/// The Apple event handler: decodes inbound events (ScriptingAECodec),
/// executes them through the 4a executor (sync-bridged per D3), and
/// encodes the result into the reply (ScriptingAECodec).
///
/// An NSObject because the AE manager messages the handler through the ObjC
/// runtime (the SwiftUI App struct is not messageable); 4c registers an
/// instance of this class with NSAppleEventManager on the GUI path.
final class ScriptingEventHandler: NSObject {

    /// Ceiling for one command's synchronous bridge. Commands are short by
    /// design (D3); this bound exists only so a wedged main-actor handoff
    /// degrades into a visible error result instead of freezing the app.
    /// It is NOT a tuning knob for slow scenarios — if the bridge needs
    /// more, the bridge is wrong (breakdown-4 executor risks: diagnose,
    /// never lengthen).
    static let handlerTimeout: TimeInterval = 5

    private let commands: ScriptingCommands

    init(commands: ScriptingCommands) {
        self.commands = commands
    }

    // MARK: A1 handler contract — the internal entry point (D6)

    /// The documented handler contract (A1): invoked SYNCHRONOUSLY ON THE
    /// MAIN THREAD by NSAppleEventManager. This method is also the
    /// internal entry point the selftest calls directly with synthesized
    /// descriptors — the same code path, no test-only seam.
    ///
    /// A1: the reply event is never nil; `descriptorType == typeNull` means
    /// the sender requested no reply and must not be touched. The command
    /// still executes in that case — side effects are the point.
    @objc func handleAppleEvent(_ event: NSAppleEventDescriptor,
                                withReplyEvent replyEvent: NSAppleEventDescriptor) {
        let wantsReply = replyEvent.descriptorType != typeNull
        let result = runCommand(event)
        if wantsReply {
            ScriptingAECodec.encode(result, into: replyEvent)
        }
    }

    // MARK: Sync bridge (D3/A4)

    /// Decodes and executes one event, synchronously. Codec failures and
    /// executor failures both surface as `.failure` results — the handler
    /// never throws into the AE manager.
    private func runCommand(_ event: NSAppleEventDescriptor) -> ScriptingAEResult {
        let command: ScriptingCommand
        do {
            command = try ScriptingAECodec.decode(event)
        } catch {
            return .failure("cannot decode event: \(error)")
        }

        let box = ScriptingHandlerBox<ScriptingAEResult>()
        Task {
            box.value = await execute(command)
        }

        // A4/D3: pump the CURRENT run loop while the Task awaits the
        // executor. On the main thread (the real AE path) this is
        // RunLoop.main — the same technique as SelfTest.waitForMainActorFlag
        // (2f), which is why main-actor delivery keeps running. NEVER
        // DispatchSemaphore.wait() here: a semaphore-parked main thread can
        // never service main-actor delivery (2f, restated in A4). Re-entrancy
        // during a pump is tolerated (D3) — no locking machinery.
        let deadline = Date().addingTimeInterval(Self.handlerTimeout)
        while box.value == nil {
            if Date() >= deadline {
                return .failure("handler timed out after \(Int(Self.handlerTimeout))s")
            }
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
            Thread.sleep(forTimeInterval: 0.002)
        }
        return box.value!
    }

    /// Executes one decoded command through the 4a executor. The executor's
    /// errors (its own, the view model's guards, the engine's) propagate as
    /// `.failure` with their description — the handler neither names nor
    /// wraps them (same discipline as the executor itself).
    private func execute(_ command: ScriptingCommand) async -> ScriptingAEResult {
        do {
            switch command {
            case .list:
                return .list(await commands.list())
            case .count:
                return .count(await commands.count())
            case .addTorrentFile(let path):
                return .torrentID(try await commands.add(torrentFileAtPath: path))
            case .addMagnet(let link):
                return .torrentID(try await commands.addMagnet(link: link))
            case .start(let id):
                try await commands.start(id: id)
                return .voidSuccess
            case .stop(let id):
                try await commands.stop(id: id)
                return .voidSuccess
            case .remove(let id):
                try await commands.remove(id: id)
                return .voidSuccess
            case .removeAndDeleteFiles(let id):
                try await commands.removeAndDeleteFiles(id: id)
                return .voidSuccess
            }
        } catch {
            return .failure(String(describing: error))
        }
    }
}

// MARK: - Handoff mailbox

/// One-slot, lock-guarded mailbox for the synchronous bridge — the handoff
/// between the pumping loop and the awaiting Task. This is NOT re-entrancy
/// machinery (D3 tolerates re-entrant AE delivery without locking); it is
/// the same discipline as SelfTest.SyncFlag: a value written on one thread,
/// polled on another.
private final class ScriptingHandlerBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?

    var value: Value? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}