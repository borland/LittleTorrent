import Foundation

// Per-torrent handle for the libtorrent engine. Keyed by TorrentID in
// LibTorrentEngine's queue-confined dictionary; implements the `Torrent`
// protocol.
//
// Threading: every bridge call happens on the ENGINE's serial queue (passed
// in at init), never on the caller's. The object is `@unchecked Sendable`
// on that basis: id is immutable and all mutable access goes through the
// queue.
//
// EVERY mutator is asynchronous inside libtorrent, so anything that writes
// and then reads back must poll — see LTSession.h's TIMING notes.
// `save_resume_data` completes via an ALERT rather than a state read.

final class LibTorrentTorrent: Torrent, @unchecked Sendable {

    let id: TorrentID

    // Strong reference to the bridge object: after engine stop() its C++
    // session is null, so queries fail cleanly instead of dangling.
    private let session: LTSession
    private let queue: DispatchQueue
    // The engine's pending-resume-request table: saveResumeData() registers
    // here; the engine's alert loop drains it when the matching
    // save_resume_data_alert arrives.
    private let resumeRegistry: ResumeRequestRegistry
    // Idle-CPU gating: the engine's wake-on-mutation hook (captures the
    // engine weakly), called ON THE ENGINE'S SERIAL QUEUE after a
    // state-affecting bridge mutation as (torrentID, marksAttention). The
    // RATE-LIMIT mutators deliberately do NOT call it: a limit changes
    // throttling only — no lifecycle state, no file naming, nothing the
    // gate cares about.
    private let onMutation: @Sendable (TorrentID, Bool) -> Void

    init(id: TorrentID, session: LTSession, queue: DispatchQueue,
         resumeRegistry: ResumeRequestRegistry,
         onMutation: @escaping @Sendable (TorrentID, Bool) -> Void) {
        self.id = id
        self.session = session
        self.queue = queue
        self.resumeRegistry = resumeRegistry
        self.onMutation = onMutation
    }

    // MARK: Status

    func status() async throws -> TorrentStatus {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<TorrentStatus, Error>) in
            queue.async {
                // nil = torrent removed or the bridge refused the query.
                guard let raw = self.session.status(forTorrent: self.id) else {
                    continuation.resume(
                        throwing: LibTorrentEngineError.statusFailed(id: self.id))
                    return
                }
                continuation.resume(returning: Self.mapStatus(raw))
            }
        }
    }

    /// Maps the bridge's raw LTStatus facts onto the TorrentStatus value
    /// type. All interpretation lives here (Swift), never in the Obj-C++
    /// bridge.
    ///
    /// Field mapping notes (vendored libtorrent):
    /// - progress: total_wanted_done / total_wanted — NOT
    ///   torrent_status::progress, which also reflects checking progress.
    /// - state: libtorrent has no "queued" state_t at ABI 2; a torrent
    ///   waiting for an active slot reads paused + auto-managed, so
    ///   paused+autoManaged -> .queued, paused alone -> .paused.
    /// - state_t::finished maps to .seeding — TorrentState has no finished
    ///   case.
    /// - etaSeconds: libtorrent exposes no eta field; derived from the
    ///   remaining wanted bytes over the current download rate.
    /// - availability: torrent_status carries no availability field at ABI 2;
    ///   the protocol allows 0.0 when unknown.
    private static func mapStatus(_ raw: LTStatus) -> TorrentStatus {
        let state: TorrentState
        if raw.paused {
            state = raw.autoManaged ? .queued : .paused
        } else {
            state = Self.mapStateRaw(raw.stateRaw)
        }

        let remaining = raw.wantedSize - raw.wantedDone
        let etaSeconds: Double?
        if state == .downloading, raw.downloadRate > 0, remaining > 0 {
            etaSeconds = Double(remaining) / Double(raw.downloadRate)
        } else {
            etaSeconds = nil
        }

        return TorrentStatus(
            name: raw.name,
            progress: raw.wantedSize > 0
                ? Double(raw.wantedDone) / Double(raw.wantedSize)
                : 0.0,
            downloadRate: raw.downloadRate,
            uploadRate: raw.uploadRate,
            state: state,
            totalSize: raw.totalSize,
            wantedSize: raw.wantedSize,
            savePath: URL(fileURLWithPath: raw.savePath),
            peerCount: raw.peerCount,
            seedCount: raw.seedCount,
            etaSeconds: etaSeconds,
            availability: 0.0,
            queuePosition: raw.queuePosition,
            autoManaged: raw.autoManaged,
            hasMetadata: raw.hasMetadata
        )
    }

    /// Maps a libtorrent `torrent_status::state_t` numeric value onto the
    /// `TorrentState`. Shared by the status snapshot and the alert loop's
    /// `state_changed_alert` mapping so the two can never disagree.
    ///
    /// - `state_t::finished` (4) maps to `.seeding`; `TorrentState` has no
    ///   finished case.
    /// - libtorrent 2.x has **no** queued `state_t`: "queued" is paused +
    ///   auto-managed, which `mapStatus` derives from the handle flags.
    static func mapStateRaw(_ raw: NSInteger) -> TorrentState {
        switch raw {
        case 1: return .checking            // checking_files
        case 2: return .fetchingMetadata    // downloading_metadata
        case 3: return .downloading         // downloading
        case 4: return .seeding             // finished (see above)
        case 5: return .seeding             // seeding
        case 7: return .checkingResumeData  // checking_resume_data
        default:
            // The ABI-2 state_t set is exactly {1,2,3,4,5,7}; anything else
            // is version drift — report the conservative non-active state.
            return .checking
        }
    }

    // MARK: Files, priorities & selection

    func files() async throws -> [TorrentFile] {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<[TorrentFile], Error>) in
            queue.async {
                // nil = torrent removed, no metadata yet, or the bridge refused.
                guard let raw = self.session.files(forTorrent: self.id) else {
                    continuation.resume(
                        throwing: LibTorrentEngineError.fileQueryFailed(id: self.id))
                    return
                }
                continuation.resume(returning: raw.map { Self.mapFile($0) })
            }
        }
    }

    func filePriorities() async throws -> [FilePriority] {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<[FilePriority], Error>) in
            queue.async {
                guard let raw = self.session.filePriorities(forTorrent: self.id) else {
                    continuation.resume(
                        throwing: LibTorrentEngineError.prioritiesQueryFailed(id: self.id))
                    return
                }
                continuation.resume(returning: raw.map { Self.mapPriority($0) })
            }
        }
    }

    func setFileSelection(indices: [Int], enabled: Bool) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard var priorities = self.session.filePriorities(forTorrent: self.id) else {
                    continuation.resume(
                        throwing: LibTorrentEngineError.prioritiesQueryFailed(id: self.id))
                    return
                }
                // Validate against the CURRENT file count before writing:
                // libtorrent would silently resize a short vector, hiding
                // the caller's mistake instead of reporting it.
                let count = priorities.count
                if let bad = indices.first(where: { $0 < 0 || $0 >= count }) {
                    continuation.resume(throwing: LibTorrentEngineError.invalidFileIndex(
                        id: self.id, index: bad))
                    return
                }
                // libtorrent's priority API takes a FULL vector (there is no
                // "set just these"), so untouched files keep their priority.
                // Set (not a loop over `indices`) so a repeated index is
                // written once.
                for index in Set(indices) {
                    priorities[index] = NSNumber(
                        value: enabled ? FilePriorityScale.normal : FilePriorityScale.dontDownload)
                }
                guard self.session.setFilePriorities(priorities, forTorrent: self.id) else {
                    continuation.resume(
                        throwing: LibTorrentEngineError.fileSelectionFailed(id: self.id))
                    return
                }
                // Idle-CPU gating: the wanted-set changed, so completion (and
                // the ".part" rename-back) can now trigger differently —
                // watch + wake.
                self.onMutation(self.id, true)
                continuation.resume()
            }
        }
    }

    func pieceStatus() async throws -> TorrentPieceStatus {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<TorrentPieceStatus, Error>) in
            queue.async {
                guard let raw = self.session.pieceInfo(forTorrent: self.id) else {
                    continuation.resume(
                        throwing: LibTorrentEngineError.pieceQueryFailed(id: self.id))
                    return
                }
                continuation.resume(returning: Self.mapPieceStatus(raw))
            }
        }
    }

    // MARK: Piece availability

    /// Per-piece swarm availability counts, indexed by piece index.
    ///
    /// An EMPTY result is the honest "the engine is not tracking
    /// availability" answer (no piece picker: complete/seeding or seed
    /// mode) and is returned as an empty array, NOT thrown. Only a query
    /// the bridge could not answer at all throws.
    func pieceAvailability() async throws -> [Int] {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<[Int], Error>) in
            queue.async {
                // nil = torrent removed, no metadata yet, or the bridge
                // refused.
                guard let raw = self.session.pieceAvailability(forTorrent: self.id) else {
                    continuation.resume(
                        throwing: LibTorrentEngineError.pieceAvailabilityQueryFailed(
                            id: self.id))
                    return
                }
                continuation.resume(returning: Self.mapPieceAvailability(raw))
            }
        }
    }

    /// Maps the bridge's raw per-piece availability blob (one int32 per
    /// piece) onto [Int] in one linear pass. No cache: the counts change
    /// with every peer connect/disconnect, so one would serve stale cells,
    /// and the pass itself is microseconds.
    private static func mapPieceAvailability(_ raw: Data) -> [Int] {
        let stride = MemoryLayout<Int32>.size
        guard raw.count >= stride else { return [] }
        // Trailing partial-int bytes (a corrupted blob) are dropped, not
        // read as a value.
        return raw.withUnsafeBytes { bytes in
            bytes.bindMemory(to: Int32.self).map { Int($0) }
        }
    }

    // MARK: - Mapping (all interpretation lives here, in Swift)

    /// libtorrent's file-priority scale (download_priority.hpp): an 8-bit
    /// scale, NOT a boolean — `dont_download = 0`, `default_priority = 4`.
    ///
    /// The protocol's `FilePriority` has exactly two cases, so the mapping is
    /// asymmetric by necessity: 0 -> `.notDownloaded`, anything else ->
    /// `.normal`; writing `.normal` means libtorrent's own DEFAULT priority
    /// (4), not the highest.
    ///
    /// These constants live in the libtorrent-aware layer and never in the
    /// Obj-C++ bridge: the bridge copies raw priorities out and pushes raw
    /// priorities back in.
    private enum FilePriorityScale {
        static let dontDownload: Int = 0
        static let normal: Int = 4
    }

    /// Maps one raw LTFile onto the TorrentFile value type.
    ///
    /// The bridge reports raw byte counts; the protocol wants a 0.0...1.0
    /// fraction, so the division happens here. A zero-byte file reports 1.0 —
    /// libtorrent's own convention (`file_progress_float`).
    ///
    /// ".part" naming: the protocol's `name` is the file's CURRENT on-disk
    /// path (raw.currentName), not the .torrent's canonical name — while
    /// incomplete the file lives under a ".part"-suffixed name and showing
    /// that is the honest answer. The original name stays reachable
    /// engine-side (raw.name) for LibTorrentEngine.enforcePartNaming.
    private static func mapFile(_ raw: LTFile) -> TorrentFile {
        TorrentFile(
            index: raw.index,
            name: raw.currentName,
            size: raw.size,
            progress: raw.size > 0
                ? Double(raw.downloaded) / Double(raw.size)
                : 1.0
        )
    }

    private static func mapPriority(_ raw: NSNumber) -> FilePriority {
        raw.intValue == FilePriorityScale.dontDownload ? .notDownloaded : .normal
    }

    /// Maps the bridge's raw piece facts onto the TorrentPieceStatus.
    /// The bridge hands back one byte per piece; the protocol wants [Bool].
    private static func mapPieceStatus(_ raw: LTPieceInfo) -> TorrentPieceStatus {
        let bits = raw.presenceBits as Data
        var havePieces: [Bool] = []
        havePieces.reserveCapacity(bits.count)
        for byte in bits {
            havePieces.append(byte != 0)
        }
        return TorrentPieceStatus(
            pieceCount: raw.pieceCount,
            pieceLength: raw.pieceLength,
            havePieces: havePieces
        )
    }

    // MARK: Peers & trackers

    /// Peers currently connected for this torrent.
    ///
    /// An EMPTY result is the normal, expected answer — a torrent with no
    /// tracker, or one whose tracker does not answer, legitimately has no
    /// peers. Only a query the bridge could not answer at all throws.
    func peers() async throws -> [TorrentPeer] {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<[TorrentPeer], Error>) in
            queue.async {
                // nil = torrent removed or the bridge refused the query.
                guard let raw = self.session.peers(forTorrent: self.id) else {
                    continuation.resume(
                        throwing: LibTorrentEngineError.peerQueryFailed(id: self.id))
                    return
                }
                continuation.resume(returning: raw.map { Self.mapPeer($0) })
            }
        }
    }

    /// Tracker announce entries for this torrent, lowest tier first.
    ///
    /// Empty is a real answer, not a failure: a `.torrent` file with no
    /// `announce` key and a magnet with no `tr=` parameter have no
    /// trackers. A metadata-less magnet still reports the trackers its
    /// magnet link carried.
    func trackers() async throws -> [TorrentTracker] {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<[TorrentTracker], Error>) in
            queue.async {
                guard let raw = self.session.trackers(forTorrent: self.id) else {
                    continuation.resume(
                        throwing: LibTorrentEngineError.trackerQueryFailed(id: self.id))
                    return
                }
                continuation.resume(returning: raw.map { Self.mapTracker($0) })
            }
        }
    }

    // MARK: - Mapping (all interpretation lives here, in Swift)

    /// The bridge hands back the individual connection-flag bits; the
    /// protocol wants one engine-reported string, so the composition
    /// happens here (see `peerFlags`).
    private static func mapPeer(_ raw: LTPeer) -> TorrentPeer {
        TorrentPeer(
            address: raw.address,
            client: raw.client,
            flags: Self.peerFlags(raw),
            progress: raw.progress,
            downloadRate: raw.downloadRate,
            uploadRate: raw.uploadRate
        )
    }

    /// Builds the protocol's `TorrentPeer.flags` string from the bridge's raw
    /// flag bits.
    ///
    /// Order is fixed so the string is comparable and readable: state, then
    /// who opened the connection, then transport, then encryption. It is
    /// never empty for a real connection — which is what makes "empty when
    /// unknown" in the protocol mean "there is no such connection" rather
    /// than "we could not tell".
    private static func peerFlags(_ raw: LTPeer) -> String {
        var parts: [String] = []
        if raw.seed { parts.append("seed") }
        if raw.connecting { parts.append("connecting") }
        if raw.awaitingHandshake { parts.append("handshake") }
        parts.append(raw.outgoingConnection ? "outgoing" : "incoming")
        if raw.utpSocket { parts.append("utp") }
        if raw.sslSocket { parts.append("ssl") }
        // libtorrent distinguishes RC4-obfuscated payloads from a
        // Diffie-Hellman-obfuscated handshake; both are "encrypted" to a UI.
        if raw.rc4Encrypted || raw.plaintextEncrypted { parts.append("encrypted") }
        return parts.joined(separator: " ")
    }

    /// Maps one raw LTTracker onto the TorrentTracker value type.
    private static func mapTracker(_ raw: LTTracker) -> TorrentTracker {
        TorrentTracker(
            announceURL: raw.announceURL,
            tier: raw.tier,
            state: Self.trackerState(raw)
        )
    }

    /// Composes the protocol's single `TorrentTracker.state` string from the
    /// bridge's raw per-endpoint facts.
    ///
    /// Failure first (it is the actionable case), then the tracker's own
    /// message, then "announcing" while a request is outstanding, then
    /// "working" once the tracker has answered validly at least once. When
    /// nothing is known — normal before any announce has completed, because
    /// libtorrent only creates a tracker's endpoints inside its own announce
    /// attempt — the empty string is returned rather than a guess.
    private static func trackerState(_ raw: LTTracker) -> String {
        if !raw.lastError.isEmpty {
            return "error: " + raw.lastError
        }
        if !raw.message.isEmpty {
            return raw.message
        }
        if raw.updating {
            return "announcing"
        }
        if raw.verified {
            return "working"
        }
        return ""
    }

    // MARK: Speed limits

    /// libtorrent's "unlimited" sentinel for a per-torrent rate limit:
    /// `torrent::set_limit_impl` normalises `limit <= 0` to unthrottled, and
    /// -1 is the sentinel the add-time limits already use.
    private static let unlimitedTorrentLimit = -1

    /// Sets this torrent's download limit; `nil` removes it.
    ///
    /// The write is asynchronous inside libtorrent, so a caller that reads
    /// `downloadLimit()` back immediately may still see the previous value.
    func setDownloadLimit(bytesPerSecond: Int?) async throws {
        try await setTorrentLimit(bytesPerSecond, kind: .download)
    }

    /// Sets this torrent's upload limit; `nil` removes it.
    func setUploadLimit(bytesPerSecond: Int?) async throws {
        try await setTorrentLimit(bytesPerSecond, kind: .upload)
    }

    /// Which direction a limit applies to. Used only to keep the download and
    /// upload paths from duplicating their bodies, and to name the direction
    /// in an error message.
    private enum LimitKind {
        case download
        case upload

        var name: String {
            switch self {
            case .download: return "download"
            case .upload: return "upload"
            }
        }
    }

    private func setTorrentLimit(_ bytesPerSecond: Int?, kind: LimitKind) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                let limit = bytesPerSecond ?? Self.unlimitedTorrentLimit
                let applied: Bool
                switch kind {
                case .download:
                    applied = self.session.setDownloadLimit(limit, forTorrent: self.id)
                case .upload:
                    applied = self.session.setUploadLimit(limit, forTorrent: self.id)
                }
                guard applied else {
                    continuation.resume(throwing: LibTorrentEngineError.limitChangeFailed(
                        id: self.id, kind: kind.name))
                    return
                }
                continuation.resume()
            }
        }
    }

    /// This torrent's download limit, or `nil` when unlimited.
    func downloadLimit() async throws -> Int? {
        try await torrentLimit(kind: .download)
    }

    /// This torrent's upload limit, or `nil` when unlimited.
    func uploadLimit() async throws -> Int? {
        try await torrentLimit(kind: .upload)
    }

    private func torrentLimit(kind: LimitKind) async throws -> Int? {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Int?, Error>) in
            queue.async {
                let raw: NSNumber?
                switch kind {
                case .download:
                    raw = self.session.downloadLimit(forTorrent: self.id)
                case .upload:
                    raw = self.session.uploadLimit(forTorrent: self.id)
                }
                guard let raw else {
                    continuation.resume(throwing: LibTorrentEngineError.limitQueryFailed(
                        id: self.id, kind: kind.name))
                    return
                }
                // libtorrent encodes "unlimited" TWO ways: -1 when this
                // torrent has no rate-limit class at all, and 0 when the
                // class exists but is unthrottled. Both mean "no limit" to
                // the protocol, which cannot express a 0-byte limit.
                let value = raw.intValue
                continuation.resume(returning: value <= 0 ? nil : value)
            }
        }
    }

    // MARK: Queueing

    /// Pauses this torrent.
    ///
    /// ⚠️ This sets libtorrent's `paused` flag and leaves `auto_managed`
    /// alone. A freshly added torrent is auto-managed, so afterwards it
    /// reads paused + auto-managed, which `status()` reports as `.queued`.
    /// Call `setAutoManage(false)` first if you need the state to read
    /// `.paused`.
    func pause() async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.session.pauseTorrent(self.id) else {
                    continuation.resume(throwing: LibTorrentEngineError.pauseFailed(id: self.id))
                    return
                }
                // Idle-CPU gating: watch + wake. The drain's torrentPaused
                // probe decides whether the torrent is DEFINITIVELY idle
                // (drop from the set) or queue-eligible (keep watching).
                self.onMutation(self.id, true)
                continuation.resume()
            }
        }
    }

    /// Resumes this torrent after `pause()`. Like `pause()`, it does not touch
    /// `auto_managed`.
    func resume() async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.session.resumeTorrent(self.id) else {
                    continuation.resume(throwing: LibTorrentEngineError.resumeFailed(id: self.id))
                    return
                }
                // Idle-CPU gating: a resume can start work (or leave the
                // torrent queued — both are "needs watching" until the
                // drain's alerts prove otherwise).
                self.onMutation(self.id, true)
                continuation.resume()
            }
        }
    }

    /// Moves this torrent one step / to the front / to the back of libtorrent's
    /// download queue.
    ///
    /// The moves are relative and clamped by libtorrent. A torrent outside
    /// the queue (a finished or seeded torrent sits at -1) cannot be moved
    /// at all.
    func moveQueuePosition(_ direction: QueueDirection) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                // Swift's Obj-C importer strips the enum's name prefix, so
                // LTQueueDirectionUp imports as `.up` — the same spelling the
                // protocol's QueueDirection uses. The types are distinct;
                // only the case names coincide.
                let bridgeDirection: LTQueueDirection
                switch direction {
                case .up: bridgeDirection = .up
                case .down: bridgeDirection = .down
                case .top: bridgeDirection = .top
                case .bottom: bridgeDirection = .bottom
                }
                guard self.session.moveQueuePosition(
                    bridgeDirection, forTorrent: self.id) else {
                    continuation.resume(throwing: LibTorrentEngineError.queueOperationFailed(
                        id: self.id, operation: "moveQueuePosition"))
                    return
                }
                // Idle-CPU gating: a queue move can promote this (or another)
                // torrent with no further user action — watch + wake.
                self.onMutation(self.id, true)
                continuation.resume()
            }
        }
    }

    /// Sets this torrent's absolute queue position (0 = the front). Positions
    /// past the end of the queue are clamped by libtorrent to the last slot.
    func setQueuePosition(_ position: Int) async throws {
        guard position >= 0 else {
            throw LibTorrentEngineError.invalidQueuePosition(id: id, position: position)
        }
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.session.setQueuePosition(position, forTorrent: self.id) else {
                    continuation.resume(throwing: LibTorrentEngineError.queueOperationFailed(
                        id: self.id, operation: "setQueuePosition"))
                    return
                }
                // Idle-CPU gating: same promotion reasoning as
                // moveQueuePosition.
                self.onMutation(self.id, true)
                continuation.resume()
            }
        }
    }

    /// Turns the engine's queue management for this torrent on or off.
    ///
    /// Turning it OFF also removes the torrent from libtorrent's auto-managed
    /// lists, so an explicit `pause()`/`resume()` afterwards is not undone by
    /// the queue manager.
    func setAutoManage(_ enabled: Bool) async throws {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.session.setAutoManage(enabled, forTorrent: self.id) else {
                    continuation.resume(throwing: LibTorrentEngineError.queueOperationFailed(
                        id: self.id, operation: "setAutoManage"))
                    return
                }
                // Idle-CPU gating: auto-manage OFF makes a following pause
                // read .paused (definitively idle); auto-manage ON makes a
                // paused torrent queue-eligible (must stay watched). Either
                // way: watch + wake, and let the drain's probe decide.
                self.onMutation(self.id, true)
                continuation.resume()
            }
        }
    }

    // MARK: Fastresume

    /// Requests fresh fast-resume data for this torrent.
    ///
    /// `torrent_handle::save_resume_data()` is ASYNCHRONOUS: the bridge posts
    /// the request and the blob arrives later as a `save_resume_data_alert`
    /// through the engine's alert loop, which correlates it back to THIS call
    /// via the shared `ResumeRequestRegistry` — the `resumeDataSaved(id:)`
    /// event carries no blob, so the pending-request table is the only way
    /// the completion can deliver the `Data` the protocol promises. The
    /// engine additionally persists the blob under its resume directory as
    /// it completes (the protocol's auto-persist promise).
    ///
    /// Fails rather than hangs, by construction: the bridge refusing, a
    /// duplicate in-flight request, the registry's bounded timeout, a
    /// `save_resume_data_failed_alert`, or a session stop mid-flight each
    /// fail the request with a specific `LibTorrentEngineError`.
    func saveResumeData() async throws -> Data {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Data, Error>) in
            queue.async {
                do {
                    // Register BEFORE the bridge call so the timeout clock
                    // starts at the request (no pop can interleave — the
                    // alert loop runs on this same serial queue).
                    try self.resumeRegistry.begin(id: self.id, continuation: continuation)
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                guard self.session.saveResumeData(self.id) else {
                    // Fail the request just registered rather than let it
                    // time out.
                    self.resumeRegistry.fail(
                        id: self.id,
                        error: LibTorrentEngineError.resumeDataRequestFailed(id: self.id))
                    return
                }
                // Idle-CPU gating: WAKE without marking attention — the
                // registry's pending request holds the alert-loop gate while
                // the blob is in flight, and marking the torrent would keep
                // the loop armed past the quit-path blob saves (which request
                // blobs for held/paused torrents — precisely the idle library
                // the gate exists to silence).
                self.onMutation(self.id, false)
            }
        }
    }
}