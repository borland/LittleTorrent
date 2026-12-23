import Foundation

// Per-torrent handle for the libtorrent engine (piece 2e).
//
// Decision 2a-Q1(a): this file lives in app/Sources/EngineLibtorrent/ — the
// only directory permitted to touch the Obj-C++ bridge. It is keyed by
// TorrentID in LibTorrentEngine's queue-confined dictionary and implements
// the frozen 2b `Torrent` protocol.
//
// Threading (decision 2a-Q3(b)): every bridge call happens on the ENGINE's
// serial queue (passed in at init), never on the caller's. The object is
// `@unchecked Sendable` on that basis: id is immutable and all mutable
// access goes through the queue.
//
// Piece 2e implements `id` and `status()` — the status snapshot path was
// pulled forward from piece 2f because 2e's file-add selftest must assert
// the torrent's name, and the frozen protocol only exposes name through
// `Torrent.status()`. Every other member remains an honest stub that throws
// `LibTorrentEngineError.notImplemented(member:)` until its piece lands
// (2g files/pieces, 2h peers/trackers, 2i limits/queueing, 2j resume).

final class LibTorrentTorrent: Torrent, @unchecked Sendable {

    let id: TorrentID

    // Strong reference to the bridge object: the LTSession Obj-C wrapper is
    // owned by the engine too, and after engine stop() its C++ session is
    // null, so queries fail cleanly (statusForTorrent returns nil) instead
    // of dangling. The engine clears its dictionary on stop regardless.
    private let session: LTSession
    // The engine's serial queue — every bridge call is hopped onto it.
    private let queue: DispatchQueue

    init(id: TorrentID, session: LTSession, queue: DispatchQueue) {
        self.id = id
        self.session = session
        self.queue = queue
    }

    // MARK: Status (piece 2e — pulled forward from 2f; see header comment)

    func status() async throws -> TorrentStatus {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<TorrentStatus, Error>) in
            queue.async {
                // nil = torrent removed or the bridge refused the query.
                // (Swift imports -statusForTorrent: as status(forTorrent:).)
                guard let raw = self.session.status(forTorrent: self.id) else {
                    continuation.resume(
                        throwing: LibTorrentEngineError.statusFailed(id: self.id))
                    return
                }
                continuation.resume(returning: Self.mapStatus(raw))
            }
        }
    }

    /// Maps the bridge's raw LTStatus facts onto the frozen TorrentStatus
    /// value type. All interpretation lives here (Swift), never in the
    /// Obj-C++ bridge.
    ///
    /// Field mapping notes (verified against the vendored headers @ f842b09):
    /// - progress: total_wanted_done / total_wanted — the protocol's "fraction
    ///   of the wanted data present". NOT torrent_status::progress, which is
    ///   "progress of the current task" (also reflects checking progress).
    /// - state: libtorrent has no "queued" state_t at ABI 2; a torrent waiting
    ///   for an active slot is represented as paused + auto-managed (see
    ///   torrent.cpp current_stats_state(): m_paused && is_auto_managed()
    ///   counts as num_queued_*_torrents). So paused+autoManaged -> .queued,
    ///   paused alone -> .paused.
    /// - state_t::finished (all wanted pieces present, some files filtered)
    ///   maps to .seeding — TorrentState has no finished case.
    /// - etaSeconds: libtorrent exposes no eta field; derived from the
    ///   remaining wanted bytes over the current payload download rate when
    ///   meaningful, nil otherwise (the protocol allows nil).
    /// - availability: torrent_status carries no availability field at ABI 2
    ///   ("piece availability is no longer tracked"); the protocol allows 0.0
    ///   when unknown.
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
    /// frozen `TorrentState`.
    ///
    /// Shared by the status snapshot above (piece 2e) and the alert loop's
    /// `state_changed_alert` mapping (piece 2f) so the two can never disagree.
    ///
    /// Mapping notes (verified against the vendored headers @ f842b09):
    /// - `state_t::finished` (4 — all wanted pieces present, some files
    ///   filtered) maps to `.seeding`; `TorrentState` has no finished case.
    /// - libtorrent 2.x has **no** queued `state_t`. "Queued" is represented as
    ///   paused + auto-managed, which `mapStatus` derives from the handle flags
    ///   rather than from `state_t` (see torrent.cpp current_stats_state()).
    static func mapStateRaw(_ raw: NSInteger) -> TorrentState {
        switch raw {
        case 1: return .checking            // checking_files
        case 2: return .fetchingMetadata    // downloading_metadata
        case 3: return .downloading         // downloading
        case 4: return .seeding             // finished (see above)
        case 5: return .seeding             // seeding
        case 7: return .checkingResumeData  // checking_resume_data
        default:
            // The ABI-2 state_t set is exactly {1,2,3,4,5,7}; anything else is
            // a libtorrent version drift — report the conservative non-active
            // state rather than guessing.
            return .checking
        }
    }

    // MARK: - Members owned by later pieces (honest stubs until 2g–2j land)

    func files() async throws -> [TorrentFile] {
        throw LibTorrentEngineError.notImplemented(member: "files (piece 2g)")
    }

    func filePriorities() async throws -> [FilePriority] {
        throw LibTorrentEngineError.notImplemented(member: "filePriorities (piece 2g)")
    }

    func setFileSelection(indices: [Int], enabled: Bool) async throws {
        throw LibTorrentEngineError.notImplemented(member: "setFileSelection (piece 2g)")
    }

    func pieceStatus() async throws -> TorrentPieceStatus {
        throw LibTorrentEngineError.notImplemented(member: "pieceStatus (piece 2g)")
    }

    func peers() async throws -> [TorrentPeer] {
        throw LibTorrentEngineError.notImplemented(member: "peers (piece 2h)")
    }

    func trackers() async throws -> [TorrentTracker] {
        throw LibTorrentEngineError.notImplemented(member: "trackers (piece 2h)")
    }

    func setDownloadLimit(bytesPerSecond: Int?) async throws {
        throw LibTorrentEngineError.notImplemented(member: "setDownloadLimit (piece 2i)")
    }

    func setUploadLimit(bytesPerSecond: Int?) async throws {
        throw LibTorrentEngineError.notImplemented(member: "setUploadLimit (piece 2i)")
    }

    func downloadLimit() async throws -> Int? {
        throw LibTorrentEngineError.notImplemented(member: "downloadLimit (piece 2i)")
    }

    func uploadLimit() async throws -> Int? {
        throw LibTorrentEngineError.notImplemented(member: "uploadLimit (piece 2i)")
    }

    func pause() async throws {
        throw LibTorrentEngineError.notImplemented(member: "pause (piece 2i)")
    }

    func resume() async throws {
        throw LibTorrentEngineError.notImplemented(member: "resume (piece 2i)")
    }

    func moveQueuePosition(_ direction: QueueDirection) async throws {
        throw LibTorrentEngineError.notImplemented(member: "moveQueuePosition (piece 2i)")
    }

    func setQueuePosition(_ position: Int) async throws {
        throw LibTorrentEngineError.notImplemented(member: "setQueuePosition (piece 2i)")
    }

    func setAutoManage(_ enabled: Bool) async throws {
        throw LibTorrentEngineError.notImplemented(member: "setAutoManage (piece 2i)")
    }

    func saveResumeData() async throws -> Data {
        throw LibTorrentEngineError.notImplemented(member: "saveResumeData (piece 2j)")
    }
}