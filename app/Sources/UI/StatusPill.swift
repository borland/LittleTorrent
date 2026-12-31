// LittleTorrent — app layer: status-pill mapping (pure Foundation; the
// SwiftUI resolution lives in Theme.swift's `PillTint.color`).
//
// Rationale for the non-obvious choices:
//  - `.stopped` uses stop.circle, deliberately NOT pause.circle — that
//    glyph means "held IN the engine". Color is reserved for real network
//    transfer; held states stay .secondary.
//  - `.checking`/`.checkingResumeData` map alike, mirroring
//    `TorrentStatusFilter.checking` (AppPreferences.swift), which treats
//    the two as one bucket.
//  - A `nil` row state (unobserved) has no pill — unknown is not a guess.
//
// Every SF Symbol name was probed against this host's AppKit before being
// pinned — a missing symbol renders as an empty box.

import Foundation

// MARK: - Tint vocabulary

/// Kept as an enum (not a `Color`) so the mapping is unit-testable
/// without a window.
enum PillTint: Hashable {
    /// Brand accent: the primary activity state (downloading).
    case accent
    /// System green: seeding (the torrent-client convention).
    case green
    /// Quiet chrome for held/transitional states; the symbol carries the
    /// distinction.
    case secondary
}

// MARK: - The pill

/// Equatable/Hashable so tests can pin the mapping as values.
struct StatusPill: Equatable, Hashable {
    let systemImage: String
    let tint: PillTint

    /// The switch over `TorrentState` is exhaustive by construction: a
    /// new state fails the build here, forcing a deliberate mapping.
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
    /// nil while no state has been observed; the view keeps the em-dash
    /// placeholder text.
    var statusPill: StatusPill? { state.map(StatusPill.forState) }
}