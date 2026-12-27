// LittleTorrent — app layer: status-pill mapping.
//
// Boundary discipline: app/Sources/UI/ — pure Foundation only (the SwiftUI
// color resolution lives in Theme.swift's `PillTint.color` extension); no
// bridge, no engine, no views.
//
// The mapping table lives in `StatusPill.forState` below (exhaustive over
// the frozen `TorrentState` enum). Rationale for the non-obvious choices:
//  - downloading gets the brand accent: it marks the PRIMARY activity
//    state. Seeding gets system green — the universal torrent-client
//    convention for "complete, uploading".
//  - `.stopped` uses stop.circle, deliberately NOT pause.circle — that
//    glyph now means "held IN the engine". Held states (paused/stopped/
//    queued) stay .secondary: quiet chrome; color is reserved for real
//    network transfer.
//  - `.checking`/`.checkingResumeData` map alike, mirroring
//    `TorrentStatusFilter.checking`, which already treats the two as one
//    bucket (AppPreferences.swift).
//  - `.fetchingMetadata` uses a down-arrow onto a doc — distinguishes it
//    from piece downloading without borrowing the accent.
//  - `.moving` uses the horizontal transfer glyph over the busier
//    four-direction "move" glyph — visual lightness in the status column.
//  - A `nil` row state (no refresh has observed one) has NO pill: the row
//    keeps the em-dash placeholder text (`RowPresentation.unknownStateText`)
//    — "unknown is not a guess".
// There is NO error-ish state to map: the frozen `TorrentState` enum has
// no error case (Engine/TorrentStatus.swift) — the absence is deliberate,
// not an omission.
//
// Symbol availability: every SF Symbol name was probed against this host's
// AppKit (NSImage(systemSymbolName:) non-nil) before being pinned — a
// missing symbol renders as an empty box, so the probe is the positive
// control.

import Foundation

// MARK: - Tint vocabulary

/// The pure tint vocabulary for status pills. Kept as an ENUM (not a
/// `Color`) so the mapping stays unit-testable without a window; the
/// SwiftUI resolution lives in Theme.swift's `PillTint.color`.
enum PillTint: Hashable {
    /// The brand accent (asset catalog `AccentColor` — light #0E8F7B,
    /// dark #25C7A8): the primary activity state (downloading).
    case accent
    /// System green: seeding (the torrent-client convention).
    case green
    /// System secondary label color: held and transitional states —
    /// quiet chrome, the symbol carries the distinction.
    case secondary
}

// MARK: - The pill

/// One status pill: the SF Symbol name + the tint vocabulary entry.
/// Equatable/Hashable so tests can pin the mapping as values.
struct StatusPill: Equatable, Hashable {
    /// The SF Symbol name (probed available on this host).
    let systemImage: String
    /// The pill's tint (see `PillTint` for the per-state rationale).
    let tint: PillTint

    /// The pill for a torrent state. The switch over `TorrentState` is
    /// exhaustive BY CONSTRUCTION: a new state added to the frozen Engine
    /// enum fails the build here, forcing a deliberate mapping decision.
    static func forState(_ state: TorrentState) -> StatusPill {
        switch state {
        case .downloading:
            return StatusPill(systemImage: "arrow.down.circle.fill",
                              tint: .accent)
        case .seeding:
            return StatusPill(systemImage: "arrow.up.circle.fill",
                              tint: .green)
        case .paused:
            return StatusPill(systemImage: "pause.circle.fill",
                              tint: .secondary)
        case .stopped:
            return StatusPill(systemImage: "stop.circle.fill",
                              tint: .secondary)
        case .queued:
            return StatusPill(systemImage: "clock.fill",
                              tint: .secondary)
        case .checking, .checkingResumeData:
            return StatusPill(systemImage: "arrow.triangle.2.circlepath",
                              tint: .secondary)
        case .fetchingMetadata:
            return StatusPill(systemImage: "arrow.down.doc",
                              tint: .secondary)
        case .allocating:
            return StatusPill(systemImage: "internaldrive.fill",
                              tint: .secondary)
        case .moving:
            return StatusPill(systemImage: "arrow.right.arrow.left",
                              tint: .secondary)
        }
    }
}

// MARK: - Row wiring

extension TorrentRow {
    /// The row's status pill, or `nil` while no refresh has observed a
    /// state — the view then keeps the em-dash placeholder text; an
    /// unknown is not a guess.
    var statusPill: StatusPill? { state.map(StatusPill.forState) }
}