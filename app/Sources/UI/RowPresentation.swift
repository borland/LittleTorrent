// LittleTorrent — app layer: row presentation formatters (piece 3c).
//
// Boundary discipline (2a-Q1(a)): this lives in app/Sources/UI/ and must
// never name a bridge type — only EngineLibtorrent/ touches the bridge. It
// depends only on the frozen value types in Engine/.
//
// These are PURE presentation formatters — no engine, no window, no state.
// They are unit-tested in XCTest (`app/Tests/RowPresentationTests.swift` —
// the 2026-12-24 XCTest migration moved the `uistate` selftest scenario's
// pure `formatters` check here; the scenario was retired entirely by the
// 2026-12-26 selftest trim), which is the point of keeping them separate
// from the view model (breakdown-3.md decision 7):
//  - progress text: one-decimal percentage (0.0 -> "0.0%", 0.4242 -> "42.4%",
//    1.0 -> "100.0%"). The fixed en_US_POSIX locale keeps the decimal point
//    and the exact strings deterministic on every host (the spec pins ASCII
//    output; a user-locale comma would break the decided format).
//  - name fallback: "Fetching metadata…" while the torrent name is empty
//    (metadata not yet fetched — `TorrentStatus.name` is "" then).
//  - state labels: 1:1 from `TorrentState`.
//  - speed text (column-headers requirement): binary-unit human-readable
//    rates from bytes/second ("1.5 KB/s"); zero is a REAL value ("0 B/s"),
//    the em-dash placeholder is reserved for the unknown state.
//  - peer text (column-headers requirement): "Peers 12 (3 seeds)" —
//    connected peers with the seeding subset in parentheses.
//  - enablement (reshaped by the 2026-12-27 pause/stop fix): a `nil` state
//    (a row whose refresh has not observed one yet — 3b) means NO enablement
//    yet: no action is available. Start = NOT active (`isActive` — which now
//    includes `.stopped`, so a stopped row shows Start: the re-add path).
//    Pause = observed AND not already `.paused` AND not `.stopped` (a QUEUED
//    torrent is now pauseable — Pause takes it out of the queue manager's
//    hands). Stop = observed AND not `.stopped` (a PAUSED torrent is now
//    stoppable — Stop is the app-level removal, meaningful on anything the
//    engine still holds). See each property for the full rationale.

import Foundation

// MARK: - Pure formatters

/// Pure presentation formatters for torrent rows. Static, side-effect-free,
/// deterministic — unit-testable without a window or an engine.
enum RowPresentation {
    /// Name shown while the torrent's name is empty (metadata not yet
    /// fetched). Pinned exactly, ellipsis included — `RowPresentationTests`
    /// asserts the string verbatim (formerly the retired `uistate`
    /// scenario).
    static let fetchingMetadataName = "Fetching metadata…"

    /// One-decimal percentage: `0.0 -> "0.0%"`, `0.4242 -> "42.4%"`,
    /// `1.0 -> "100.0%"` (decision 7).
    ///
    /// The en_US_POSIX locale is explicit so the decimal separator and the
    /// rounding are host-independent — the decided format is pinned ASCII.
    static func progressText(_ progress: Double) -> String {
        String(format: "%.1f%%",
               locale: Locale(identifier: "en_US_POSIX"),
               arguments: [progress * 100.0])
    }

    /// The torrent name to show: the raw name when non-empty, otherwise the
    /// metadata fallback.
    static func displayName(_ name: String) -> String {
        name.isEmpty ? fetchingMetadataName : name
    }

    /// Human-readable label for a state, 1:1 from `TorrentState`.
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

    // MARK: Speeds & peer counts (column-headers requirement)

    /// Status-column placeholder while no refresh pass has observed a state
    /// (`TorrentRow.state == nil` — a row created by a successful add).
    /// Pinned exactly (em dash U+2014 — `RowPresentationTests` asserts the
    /// string verbatim); the same "not observed yet" semantics
    /// `startEnabled`/`stopEnabled` already derive from a nil state.
    static let unknownStateText = "—"

    /// Human-readable download/upload rate from bytes/second.
    ///
    /// Decided format (pinned by `RowPresentationTests`):
    ///  - BINARY units (1024-based, the torrent-client convention —
    ///    qBittorrent/Transmission display this way), labeled KB/s, MB/s,
    ///    GB/s, TB/s.
    ///  - Below 1 KB: whole bytes, no decimal ("0 B/s", "999 B/s",
    ///    "1023 B/s").
    ///  - At/above 1 KB: one decimal ("1.0 KB/s", "1.5 KB/s", "1.0 MB/s").
    ///    The en_US_POSIX locale keeps the decimal point pinned ASCII,
    ///    exactly like `progressText`.
    ///  - ZERO is a REAL value, rendered "0 B/s" — NOT the em-dash unknown
    ///    placeholder. Rationale: the engine always reports a rate (0 = no
    ///    traffic right now), and the row model cannot distinguish "engine
    ///    says 0" from "not polled yet" — the same honest-zero choice
    ///    `progress`'s 0.0 default already makes for a fresh row ("0.0%").
    ///  - Negative input clamps to 0 (defensive: rates are engine facts and
    ///    are never negative in practice; the clamp keeps the formatter
    ///    total).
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

    /// Connected-peer readout: "Peers \(peerCount) (\(seedCount) seeds)".
    ///
    /// Data semantics (frozen `TorrentStatus` docs + libtorrent):
    /// `peerCount` is ALL connected peers and `seedCount` is the SUBSET of
    /// those that are seeds — so "Peers 12 (3 seeds)" reads "12 connected,
    /// 3 of them seeding". Zero states render the real zeros ("Peers 0
    /// (0 seeds)") — same honest-zero rationale as `speedText`; the
    /// em-dash placeholder is reserved for the genuinely-unknown state
    /// (`TorrentRow.state == nil`). Negative inputs clamp to 0 (defensive).
    ///
    /// Inconsistent input (`seedCount > peerCount`) renders AS REPORTED —
    /// it cannot come from the engine (the frozen `TorrentStatus` docs
    /// define `seedCount` as the seeding SUBSET of `peerCount`), and
    /// clamping the seed count to the peer count would FABRICATE a fact
    /// the engine did not report. Rendering the inconsistency is the
    /// honest readout (`RowPresentationTests` pins this decision).
    static func peerText(seedCount: Int, peerCount: Int) -> String {
        "Peers \(max(0, peerCount)) (\(max(0, seedCount)) seeds)"
    }
}

// MARK: - Row presentation

extension TorrentRow {
    /// Name to show in the row (metadata fallback while empty).
    var displayName: String { RowPresentation.displayName(name) }

    /// One-decimal percentage text for the row's progress.
    var progressText: String { RowPresentation.progressText(progress) }

    /// State label, or `nil` while no refresh has observed a state.
    var stateLabel: String? { state.map(RowPresentation.stateLabel) }

    /// Status-column text: the state label, or the em-dash placeholder
    /// while no refresh has observed a state (column-headers requirement —
    /// the Status column always shows SOMETHING; `nil` is an unknown, not
    /// a blank).
    var statusText: String { stateLabel ?? RowPresentation.unknownStateText }

    /// Download-speed readout with the down-arrow glyph ("↓ 1.5 KB/s").
    /// The glyph lives HERE (presentation composition), not in
    /// `speedText` — the formatter stays a pure rate format, and the row
    /// wiring is what pins arrow-to-field pairing (a swapped arrow fails
    /// `RowPresentationTests`' wiring probe).
    var downSpeedText: String { "↓ " + RowPresentation.speedText(downloadRate) }

    /// Upload-speed readout with the up-arrow glyph ("↑ 1.5 KB/s").
    var upSpeedText: String { "↑ " + RowPresentation.speedText(uploadRate) }

    /// Connected peers/seeds readout ("Peers 12 (3 seeds)") — see
    /// `RowPresentation.peerText` for the data semantics and zero states.
    var peerSeedText: String {
        RowPresentation.peerText(seedCount: seedCount, peerCount: peerCount)
    }

    /// Whether Start is available: the torrent is NOT active. A `nil` state
    /// (no refresh has observed one yet) means no enablement — NOT "paused",
    /// NOT "active" (3b's raw-fact note; `RowPresentationTests`' fresh-row
    /// test pins this — formerly the retired `uistate` scenario).
    /// `.queued` reads Start-available — correct per decision 7.
    /// `.stopped` reads Start-available TOO, and for free: the 2026-12-27
    /// pause/stop fix put `.stopped` in `TorrentState.isActive`'s
    /// not-active set (TorrentStatus.swift), and Start on a stopped row is
    /// the re-add path (TorrentListViewModel.start).
    var startEnabled: Bool { state.map { !$0.isActive } ?? false }

    /// Whether Stop is available: a state has been observed and the torrent
    /// is NOT already Stopped. A `nil` state means no enablement yet.
    ///
    /// Reshaped by the 2026-12-27 pause/stop fix: Stop is now the APP-LEVEL
    /// operation (saveResumeData + removeTorrent — the torrent leaves the
    /// engine's view, the row shows `.stopped`), so its predicate is
    /// "the engine still holds it and we know its state":
    ///  - `.paused` IS stoppable now — the old derivation excluded it
    ///    because Stop meant "keep it down" (idempotent on paused); the
    ///    new Stop means "take it out of the engine's hands", which is
    ///    meaningful on a paused torrent (its blob is saved, its row
    ///    becomes Stopped). The 2026-12-26 Stop-on-paused fix's hazard is
    ///    gone: Pause itself now clears auto-manage, so nothing reads
    ///    `.queued`-via-bare-pause anymore;
    ///  - `.stopped` is NOT stoppable — Stop on a stopped row is an
    ///    idempotent no-op in the view model; the button honestly disables
    ///    (the same "nothing to do" rule);
    ///  - `nil` — no refresh has observed a state yet (3b).
    var stopEnabled: Bool {
        guard let state else { return false }
        return state != .stopped
    }

    /// Whether Pause is available (improvement 2; reshaped by the
    /// 2026-12-27 pause/stop fix): a state has been observed, the torrent
    /// is NOT already `.paused`, and it is NOT `.stopped`. A `nil` state
    /// means no enablement yet.
    ///
    /// The old derivation (`isActive` alone) disabled Pause on `.queued`
    /// rows — but Pause's new meaning is "hold it AND take it out of the
    /// queue manager's hands" (`setAutoManage(false)` THEN `pause()`),
    /// which is EXACTLY what a queued torrent needs: a queued torrent is
    /// queue-eligible, and libtorrent may promote it with no user action.
    /// Pause-on-queued makes the hold observably final. `.paused` stays
    /// disabled (already paused AND already out of auto-manage — the
    /// sequence would be a no-op), and `.stopped` stays disabled (no
    /// engine membership to pause; Start is the way back).
    /// NOT the same derivation as `stopEnabled`: the two mean different
    /// things now ("hold in the engine" vs "leave the engine"). Keep them
    /// separate properties so a future change to one does not silently
    /// move the other.
    var pauseEnabled: Bool {
        guard let state else { return false }
        return state != .paused && state != .stopped
    }
}