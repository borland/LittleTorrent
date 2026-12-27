// LittleTorrent — app layer: status-pill mapping (Minor Aesthetics
// "Status pills & SF Symbols" requirement, improvements.md 2026-12-27).
//
// Boundary discipline (2a-Q1(a)): app/Sources/UI/ — pure Foundation only
// (the SwiftUI color resolution lives in Theme.swift's `PillTint.color`
// extension); no bridge, no engine, no views.
//
// The requirement: instead of plain text for Status, a small colored Label
// — the user's examples: teal arrow.down.circle.fill for Downloading, green
// arrow.up.circle.fill for Seeding, secondary pause.circle.fill for Paused.
// `TorrentState` (the Engine enum) has TEN states since the 2026-12-27
// pause/stop fix added `.stopped`, so this mapping covers all ten plus the
// nil ("not observed yet") row case:
//
//  - `.downloading`       -> arrow.down.circle.fill, .accent
//        The user's named mapping. The brand accent (teal) marks the
//        PRIMARY activity state — the app's identity color on what the
//        user came for.
//  - `.seeding`           -> arrow.up.circle.fill, .green
//        The user's named mapping. System green is the universal
//        torrent-client convention for "complete, uploading".
//  - `.paused`            -> pause.circle.fill, .secondary
//        The user's named mapping. Held: quiet chrome, the pre-pill
//        status text was already .secondary.
//  - `.stopped`           -> stop.circle.fill, .secondary
//        Added with the state itself (2026-12-27 pause/stop fix): the
//        torrent is out of the ENGINE's view but the app still knows it.
//        The stop glyph is the only honest name for it (deliberately NOT
//        pause.circle — that glyph now means "held IN the engine");
//        secondary keeps the held family quiet, like .paused/.queued.
//        Symbol probed available on this host alongside the rest (see
//        below; StatusPillTests re-probes it at runtime).
//  - `.queued`            -> clock.fill, .secondary
//        Waiting for an active slot (paused && auto-managed). A clock
//        reads "waiting"; secondary keeps held states visually quiet —
//        color is reserved for real network transfer (accent/green above).
//  - `.checking` /
//    `.checkingResumeData` -> arrow.triangle.2.circlepath, .secondary
//        Verification in progress — the cycle glyph. Both map alike,
//        mirroring `TorrentStatusFilter.checking`, which already treats
//        the two as one bucket (AppPreferences.swift).
//  - `.fetchingMetadata`  -> arrow.down.doc, .secondary
//        Pulling metadata (the document) from peers — a down-arrow onto a
//        doc distinguishes it from piece downloading without borrowing
//        the accent.
//  - `.allocating`        -> internaldrive.fill, .secondary
//        Reserving disk space — the drive glyph names the resource.
//  - `.moving`            -> arrow.right.arrow.left, .secondary
//        Files relocating to a new save path — the horizontal transfer
//        glyph (chosen over the busier four-direction "move" glyph for
//        visual lightness in the status column — resizable, 120 pt
//        default since the 2026-12-27 width fix; TorrentColumnWidths).
//  - `nil` (no refresh has observed a state — a just-added row, 3b) has
//        NO pill: the row keeps the em-dash placeholder text
//        (`RowPresentation.unknownStateText`) — same "unknown is not a
//        guess" discipline as the enablement rules and the status filter
//        (F4). `TorrentRow.statusPill` is nil there; the view falls back
//        to the plain text.
//
// There is NO error-ish state to map: the frozen `TorrentState` enum has
// no error case (Engine/TorrentStatus.swift) — noted so the absence is
// deliberate, not an omission.
//
// Symbol availability: every name below was probed against this host's
// AppKit (NSImage(systemSymbolName:) non-nil, 2026-12-27) before being
// pinned — a missing symbol renders as an empty box, so the probe is the
// positive control.
//
// Unit-tested in `StatusPillTests.swift` (every state covered, the table
// guarded against silent shrinkage, the row wiring probed).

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
    /// The SF Symbol name (probed available on this host — see the file
    /// header).
    let systemImage: String
    /// The pill's tint (see `PillTint` for the per-state rationale).
    let tint: PillTint

    /// The pill for a torrent state — the mapping table documented in the
    /// file header. The switch over `TorrentState` is exhaustive BY
    /// CONSTRUCTION: a new state added to the frozen Engine enum fails the
    /// build here, forcing a deliberate mapping decision.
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
    /// state (3b — the view then keeps the em-dash placeholder text; an
    /// unknown is not a guess, the same discipline as the enablement rules).
    var statusPill: StatusPill? { state.map(StatusPill.forState) }
}