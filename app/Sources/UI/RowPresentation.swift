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
//  - enablement: Start/Pause availability derive from `TorrentState.isActive`
//    (TorrentStatus.swift:37–45); Stop derives from "not already hard-stopped"
//    (`state != .paused` — the Stop-on-paused bug fix, improvements.md
//    2026-12-26; see `stopEnabled` for the full rationale). A `nil` state (a
//    row whose refresh has not observed one yet — 3b) means NO enablement
//    yet: no action is available. Note `.queued` is not active, so a freshly
//    added torrent shows Start as available — correct per the default_flags
//    fact (decision 7), not a bug — and Stop is ALSO available: a `.queued`
//    torrent (fresh OR just soft-paused) is exactly what hard-Stop exists
//    for.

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
    var startEnabled: Bool { state.map { !$0.isActive } ?? false }

    /// Whether Stop is available: the torrent is NOT already hard-stopped.
    /// A `nil` state means no enablement yet.
    ///
    /// Stop-on-paused (improvements.md bug fix, 2026-12-26): a bare Pause
    /// leaves the torrent paused && auto-managed, which reads `.queued` —
    /// and `.queued.isActive` is false. Keying Stop off `isActive` alone
    /// therefore DISABLED Stop on exactly the torrent the user most needs
    /// it on: after a Pause they had to Start the torrent again before
    /// hard-Stopping it. Stop's meaning is "keep it down" —
    /// `setAutoManage(false)` THEN `pause()` (TorrentListViewModel.stop) —
    /// which is meaningful for EVERY state except:
    ///  - `.paused` — already hard-stopped: both calls are idempotent
    ///    no-ops, so the button would promise nothing (the same
    ///    "nothing to do" rule Pause applies to inactive torrents);
    ///  - `nil` — no refresh has observed a state yet (3b).
    /// `.queued` — freshly added OR just soft-paused — is Stop-able, and
    /// that is the POINT: the hard stop is precisely what makes a bare
    /// pause stick (the auto-manager is entitled to un-pause it otherwise).
    /// `isActive` remains the right predicate for Pause ("nothing to pause"
    /// when inactive), the status filters, and the persistence mirror —
    /// only Stop's derivation changed. No Engine-surface change was needed:
    /// the row's `TorrentState` already distinguishes `.paused` from
    /// `.queued`.
    var stopEnabled: Bool {
        guard let state else { return false }
        return state != .paused
    }

    /// Whether Pause is available (improvement 2): the torrent IS active —
    /// a paused/queued torrent has nothing to pause (its paused flag is
    /// already set, and on an auto-managed torrent the queue manager is
    /// entitled to un-pause a bare pause anyway); a `nil` state means no
    /// enablement yet. NOT the same derivation as `stopEnabled`: Pause
    /// means "temporarily hold", which only an ACTIVE torrent needs; Stop
    /// means "keep it down", which every torrent except an already
    /// hard-stopped one needs. Keep them separate properties so a future
    /// change to one does not silently move the other.
    var pauseEnabled: Bool { state?.isActive ?? false }
}