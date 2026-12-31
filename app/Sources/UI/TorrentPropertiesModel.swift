// LittleTorrent — app layer: the Properties sub-window's data model — one
// torrent's live facts; the view is thin over it. UI code here must never
// name a bridge type.
//
// Availability zero states: nil = the query failed or there is no
// metadata; EMPTY = the honest "engine is not tracking availability"
// answer (libtorrent has no piece picker when the torrent is
// complete/seeding or seed mode is on; a merely paused torrent answers
// with zeros). Empty is a real answer, never nil.
//
// The piece grid has exactly two colors: libtorrent's richer per-piece
// vocabulary is collapsed by the bridge into a one-byte-per-piece
// presence bitmap (0 = absent, 1 = fully present).
//
// Refresh contract:
//  - Driven by the view's `.task` loop, not a Timer: the model's lifetime
//    is the window's and `.task` cancels automatically. Event wake-ups
//    are deliberately not wired — the engine exposes ONE event handler
//    (the list view model owns it; `setEventHandler` REPLACES), so this
//    window polls instead of competing for the handler.
//  - A nil lookup publishes `.absent` and KEEPS POLLING — absence is
//    never terminal (a stopped torrent lands here deliberately; Starting
//    it self-heals the window).
//  - A present torrent whose `status()` throws keeps the LAST observation
//    — never a fabricated `.absent`.
//  - A throwing per-section query publishes nil for THAT section only;
//    the status snapshot still publishes.

import Foundation

// MARK: - Snapshot

/// One refresh pass's facts. The optionals are per-section because each
/// query can fail independently; nil means "unavailable this pass" —
/// never "empty".
struct TorrentPropertiesSnapshot: Equatable {
    var status: TorrentStatus
    var files: [TorrentFile]?
    var pieces: TorrentPieceStatus?
    var availability: [Int]?
}

/// The Properties window's content state.
enum TorrentPropertiesState: Equatable {
    case loading
    case available(TorrentPropertiesSnapshot)
    /// NOT terminal: the view keeps polling and a later pass can return
    /// to `.available` (self-healing).
    case absent
}

// MARK: - Model

@MainActor
final class TorrentPropertiesModel: ObservableObject {

    /// 1 s, matching the list's polling timer.
    nonisolated static let refreshIntervalNanoseconds: UInt64 = 1_000_000_000

    /// Starts `.loading`: the window must not claim absence before it has
    /// looked.
    @Published private(set) var state: TorrentPropertiesState = .loading

    let torrentID: TorrentID

    /// Test seam: production wires `AppSessionHolder.torrent(id:)`; tests
    /// inject a closure over a fake engine.
    private let lookup: @MainActor (TorrentID) async -> (any Torrent)?

    init(
        torrentID: TorrentID,
        lookup: @escaping @MainActor (TorrentID) async -> (any Torrent)?
    ) {
        self.torrentID = torrentID
        self.lookup = lookup
    }

    func refresh() async {
        guard let torrent = await lookup(torrentID) else {
            state = .absent
            return
        }
        // A status throw keeps the last observation — the NEXT pass
        // decides absence via the lookup (or re-reads cleanly).
        guard let status = try? await torrent.status() else { return }
        // The per-torrent queries fail independently; the view branches
        // on hasMetadata to tell "not yet" from "failed".
        let files = try? await torrent.files()
        let pieces = try? await torrent.pieceStatus()
        let availability = try? await torrent.pieceAvailability()
        state = .available(TorrentPropertiesSnapshot(
            status: status, files: files, pieces: pieces,
            availability: availability))
    }
}