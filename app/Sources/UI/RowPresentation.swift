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
//  - enablement: start/stop availability derived from `TorrentState.isActive`
//    (TorrentStatus.swift:37–45). A `nil` state (a row whose refresh has not
//    observed one yet — 3b) means NO enablement yet: neither Start nor Stop
//    is available. Note `.queued` is not active, so a freshly added torrent
//    shows Start as the available action — correct per the default_flags fact
//    (decision 7), not a bug.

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
}

// MARK: - Row presentation

extension TorrentRow {
    /// Name to show in the row (metadata fallback while empty).
    var displayName: String { RowPresentation.displayName(name) }

    /// One-decimal percentage text for the row's progress.
    var progressText: String { RowPresentation.progressText(progress) }

    /// State label, or `nil` while no refresh has observed a state.
    var stateLabel: String? { state.map(RowPresentation.stateLabel) }

    /// Whether Start is available: the torrent is NOT active. A `nil` state
    /// (no refresh has observed one yet) means no enablement — NOT "paused",
    /// NOT "active" (3b's raw-fact note; `RowPresentationTests`' fresh-row
    /// test pins this — formerly the retired `uistate` scenario).
    /// `.queued` reads Start-available — correct per decision 7.
    var startEnabled: Bool { state.map { !$0.isActive } ?? false }

    /// Whether Stop is available: the torrent IS active. A `nil` state means
    /// no enablement yet.
    var stopEnabled: Bool { state?.isActive ?? false }

    /// Whether Pause is available (improvement 2): the torrent IS active —
    /// same derivation as `stopEnabled` (a paused/queued torrent has
    /// nothing to pause; a `nil` state means no enablement yet). The flags
    /// are equal in VALUE but distinct in MEANING: Stop is the hard
    /// setAutoManage(false)+pause, Pause the bare queue-respecting pause
    /// (TorrentListViewModel.pause(id:)). Keep them separate properties so
    /// a future change to one does not silently move the other.
    var pauseEnabled: Bool { state?.isActive ?? false }
}