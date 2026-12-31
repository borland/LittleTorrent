// LittleTorrent — app layer: row presentation formatters (pure; UI code
// here must never name a bridge type).
//
// The en_US_POSIX locale keeps decimal separators and rounding
// host-independent — a user-locale comma would break the format.
//
// Enablement: a `nil` state (unobserved) means NO enablement — an unknown
// state claims no action. See each property for the rationale.

import Foundation

// MARK: - Pure formatters

enum RowPresentation {
    /// Pinned exactly, ellipsis included.
    static let fetchingMetadataName = "Fetching metadata…"

    /// One-decimal percentage: `0.0 -> "0.0%"`, `1.0 -> "100.0%"`.
    static func progressText(_ progress: Double) -> String {
        String(format: "%.1f%%",
               locale: Locale(identifier: "en_US_POSIX"),
               arguments: [progress * 100.0])
    }

    static func displayName(_ name: String) -> String {
        name.isEmpty ? fetchingMetadataName : name
    }

    static func stateLabel(_ state: TorrentState) -> String {
        switch state {
        case .paused: return "Paused"
        case .stopped: return "Stopped"
        case .checking: return "Checking"
        case .checkingResumeData: return "Checking resume data"
        case .fetchingMetadata: return "Fetching metadata"
        case .queued: return "Queued"
        case .downloading: return "Downloading"
        case .seeding: return "Seeding"
        case .allocating: return "Allocating"
        case .moving: return "Moving"
        }
    }

    // MARK: Speeds & peer counts

    /// Pinned exactly (em dash U+2014).
    static let unknownStateText = "—"

    /// Binary (1024-based) units, the torrent-client convention. ZERO is
    /// a real value ("0 B/s"), not the unknown placeholder — the engine
    /// always reports a rate, and the row model cannot distinguish "engine
    /// says 0" from "not polled yet". Negative input clamps to 0
    /// (defensive; keeps the formatter total).
    static func speedText(_ bytesPerSecond: Int) -> String {
        let rate = Double(max(0, bytesPerSecond))
        if rate < 1024.0 {
            return String(format: "%.0f B/s",
                           locale: Locale(identifier: "en_US_POSIX"),
                           arguments: [rate])
        }
        let units = ["KB/s", "MB/s", "GB/s", "TB/s"]
        var value = rate / 1024.0
        var unitIndex = 0
        while value >= 1024.0 && unitIndex < units.count - 1 {
            value /= 1024.0
            unitIndex += 1
        }
        return String(format: "%.1f %@",
                       locale: Locale(identifier: "en_US_POSIX"),
                       arguments: [value, units[unitIndex]])
    }

    /// `peerCount` is ALL connected peers; `seedCount` is the seeding
    /// SUBSET. Inconsistent input (`seedCount > peerCount`) renders as
    /// reported — clamping would fabricate a fact the engine did not
    /// report.
    static func peerText(seedCount: Int, peerCount: Int) -> String {
        "Peers \(max(0, peerCount)) (\(max(0, seedCount)) seeds)"
    }
}

// MARK: - Row presentation

extension TorrentRow {
    var displayName: String { RowPresentation.displayName(name) }

    var progressText: String { RowPresentation.progressText(progress) }

    /// nil while no refresh has observed a state.
    var stateLabel: String? { state.map(RowPresentation.stateLabel) }

    /// The Status column always shows something; nil is an unknown, not
    /// a blank.
    var statusText: String { stateLabel ?? RowPresentation.unknownStateText }

    /// The glyph lives here (presentation composition), not in
    /// `speedText` — the formatter stays a pure rate format.
    var downSpeedText: String { "↓ " + RowPresentation.speedText(downloadRate) }

    var upSpeedText: String { "↑ " + RowPresentation.speedText(uploadRate) }

    var peerSeedText: String {
        RowPresentation.peerText(seedCount: seedCount, peerCount: peerCount)
    }

    /// `.stopped` reads Start-available: it is in `isActive`'s not-active
    /// set, and Start on a stopped row is the re-add path.
    var startEnabled: Bool { state.map { !$0.isActive } ?? false }

    /// Stop is app-level (saveResumeData + removeTorrent — the torrent
    /// leaves the engine), so `.paused` IS stoppable and `.stopped` is
    /// not (a no-op the button honestly disables).
    var stopEnabled: Bool {
        guard let state else { return false }
        return state != .stopped
    }

    /// Pause means "hold AND take out of the queue manager's hands"
    /// (`setAutoManage(false)` then `pause()`), which is what a `.queued`
    /// torrent needs — libtorrent may otherwise promote it with no user
    /// action. NOT the same derivation as `stopEnabled`: keep them
    /// separate so a change to one does not silently move the other.
    var pauseEnabled: Bool {
        guard let state else { return false }
        return state != .paused && state != .stopped
    }

    /// `.queued` is the queue manager's graceful pause (paused +
    /// auto-managed); force start takes the torrent out of the manager's
    /// hands and runs it even at or over the queue limit. `.paused` is a
    /// user hold — force-starting would override it; active states are
    /// already running; `.stopped` has no engine membership.
    var forceStartEnabled: Bool { state == .queued }

    /// `.queued` is the one state in the manager's wait queue — moving to
    /// the top wins the next free slot ahead of other queued torrents.
    /// `.paused` is out of the manager's hands (a move would be inert);
    /// active torrents hold a slot; `.stopped` has no queue position.
    var moveToTopEnabled: Bool { state == .queued }
}