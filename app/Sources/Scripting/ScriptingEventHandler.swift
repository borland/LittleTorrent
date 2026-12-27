// LittleTorrent — app layer: Apple event handler plumbing.
//
// Boundary rule: this directory never names a bridge type (see
// ScriptingCommands.swift). The handler talks only to ScriptingCommands,
// so it inherits every guarantee the executor has.
//
// Handler contract: NSAppleEventManager invokes the @objc handler
// SYNCHRONOUSLY ON THE MAIN THREAD, but the view model is @MainActor
// async. The bridge pumps the current run loop while a Task awaits the
// result — NEVER DispatchSemaphore.wait() on the main thread: a
// semaphore-parked main thread can never service main-actor delivery.
// Re-entrancy during a pump is tolerated; the one lock-guarded slot
// below is the handoff mailbox, not a re-entrancy guard.
//
// The @objc method is also the internal entry point the selftest calls
// directly with synthesized descriptors — the same code path
// NSAppleEventManager invokes, so the plumbing is testable headlessly.
//
// Reply envelope: the reply's direct object is a record with keyword
// 'rslt' ("ok"/"error"), optionally 'rval' (the command's value — an AE
// list of records for `list`, an int32 for `count`, a string torrent id
// for the adds, ABSENT for the void mutations) and 'rerr' (the message)
// on error. The SDK doesn't expose the standard AE error attributes, so
// the suite carries its own self-describing error shape.

import Foundation

// MARK: - AE constants

/// The suite's Apple-event constants. Codes are hex — the big-endian
/// bytes of the four-character code, spelled out in each comment. These
/// MUST match what LittleTorrent.sdef declares; a mismatch shows up as
/// "command not understood".
enum ScriptingAE {
    // Event class 'LTor' — the custom suite.
    static let eventClass: UInt32 = 0x4C546F72

    // Command event ids.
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

/// Codec failures — the AE plumbing layer's own errors.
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
/// results into reply descriptors. Pure plumbing — it never touches the
/// view model or engine; execution is the handler's job.
enum ScriptingAECodec {

    // MARK: Decode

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

    private static func directObjectString(_ event: NSAppleEventDescriptor) throws -> String {
        guard let value = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              !value.isEmpty else {
            throw ScriptingAEError.missingParameter("keyDirectObject")
        }
        return value
    }

    // MARK: Encode

    /// Encodes the result into the reply event's direct object. The
    /// caller has already checked that a reply is wanted.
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

/// The outcome of one decoded command, in AE-plumbing terms.
enum ScriptingAEResult {
    case list([ScriptingTorrentRecord])
    case count(Int)
    case torrentID(TorrentID)
    case voidSuccess
    case failure(String)
}

// MARK: - Handler

/// The Apple event handler: decodes inbound events, executes them through
/// ScriptingCommands (sync-bridged), and encodes the result into the
/// reply.
///
/// An NSObject because the AE manager messages handlers through the ObjC
/// runtime — a SwiftUI App struct is not messageable.
final class ScriptingEventHandler: NSObject {

    /// Ceiling for one command's synchronous bridge. Commands are short
    /// by design; this exists only so a wedged main-actor handoff shows
    /// up as a visible error instead of freezing the app. Not a tuning
    /// knob — if the bridge needs more, the bridge is wrong.
    static let handlerTimeout: TimeInterval = 5

    private let commands: ScriptingCommands

    init(commands: ScriptingCommands) {
        self.commands = commands
    }

    // MARK: Handler contract — the internal entry point

    /// Invoked SYNCHRONOUSLY ON THE MAIN THREAD by NSAppleEventManager.
    /// Also the internal entry point the selftest calls directly with
    /// synthesized descriptors — same code path, no test-only seam.
    ///
    /// The reply event is never nil; `descriptorType == typeNull` means
    /// the sender requested no reply and it must not be touched. The
    /// command still runs in that case — side effects are the point.
    @objc func handleAppleEvent(_ event: NSAppleEventDescriptor,
                                withReplyEvent replyEvent: NSAppleEventDescriptor) {
        let wantsReply = replyEvent.descriptorType != typeNull
        let result = runCommand(event)
        if wantsReply {
            ScriptingAECodec.encode(result, into: replyEvent)
        }
    }

    // MARK: Sync bridge

    /// Decodes and executes one event. Codec and executor failures both
    /// come back as `.failure` results — the handler never throws into
    /// the AE manager.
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

        // Pump the current run loop while the Task awaits the executor —
        // on the main thread that keeps main-actor delivery running.
        // NEVER DispatchSemaphore.wait() here: a semaphore-parked main
        // thread can never service main-actor delivery. Re-entrancy
        // during a pump is tolerated; no locking machinery.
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

/// One-slot, lock-guarded mailbox between the pumping loop and the
/// awaiting Task — a value written on one thread, polled on another.
/// Not re-entrancy machinery; re-entrant AE delivery is tolerated.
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