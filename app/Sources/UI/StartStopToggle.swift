// LittleTorrent — app layer: the toolbar Start/Stop toggle's PURE
// derivation — ONE button whose icon and action flip with the selection.
//
// Boundary discipline: app/Sources/UI/, names only the frozen Engine value
// types (TorrentRow is UI-layer) and Foundation. NO platform call lives
// here — TorrentListView.swift wires the button (icon, tooltip, action).
//
// 1. THE RULE — a two-step read of the selection over TWO predicates:
//    the start step binds the SAME row predicate the context menu's
//    Start binds (`TorrentRow.startEnabled`, RowPresentation.swift —
//    re-deriving it here would let the toolbar drift from the menu);
//    the stop step binds `TorrentState.isActive` (Engine/TorrentStatus.swift),
//    a STRICTER read than the menu's `stopEnabled` BY DESIGN — the "Why
//    not `.stop` for a paused selection" note below records the reasoning:
//     - `.stop` when ANY target row's observed state `.isActive` — at
//       least one selected torrent is running (downloading/seeding/
//       checking/…), so the button's job is to stop it. The bulk Stop
//       then addresses the WHOLE selection under the documented bulk
//       contract: rows that do not need it absorb it idempotently
//       (stop-on-stopped is a no-op in the view model), so per-row
//       filtering is never needed.
//     - Otherwise `.start` when ANY target row is startable
//       (`startEnabled`: observed and not active — `.paused` resumes,
//       `.stopped` re-adds). This covers the all-paused and all-stopped
//       selections (play is the natural affordance for both) and any
//       mix whose only non-stopped rows are paused/stopped.
//     - Otherwise `nil` — the button disables: an empty selection, or
//       rows whose state has never been observed (nil-state honesty: an
//       unknown state claims no action, the same rule the row predicates
//       derive from).
//    Why not `.stop` for a paused selection: `.paused` rows are
//    `stopEnabled` too, but a selection the user has paused reads "not
//    started" — the play affordance (resume) is what the toggle should
//    offer, and Stop remains in the context menu for the "leave the
//    engine" reading. The `.isActive`-first rule keeps the two meanings
//    separate: the icon flips to stop exactly when something is RUNNING.
//
// 2. TITLES — the same words the context menu uses ("Start"/"Stop"),
//    pinned as constants here so the toolbar's tooltip/accessibility
//    label cannot drift from the action's name.
//
// 3. SYMBOLS — "stop"/"play": the transport-control convention, OUTLINE
//    weight to match the toolbar's other icons (plus, folder,
//    info.circle — the same reason RevealInFinder rejected filled
//    variants). The functions are TOTAL over `Action?`: the disabled
//    button (nil action) renders `.start`'s affordance — with nothing
//    addressable, the neutral disabled "Start" is the honest reading.

import Foundation

/// The pure derivation for the toolbar Start/Stop toggle (see the file
/// header for the rule, titles, and symbols). Static, side-effect-free,
/// deterministic — unit-testable without a window or an engine.
enum StartStopToggle {

    /// The two actions the toggle can represent.
    enum Action: Equatable {
        case start
        case stop
    }

    /// The action's name in the toolbar tooltip and accessibility label —
    /// the same words as the context menu's buttons.
    static func title(for action: Action?) -> String {
        switch action ?? .start {
        case .start: return "Start"
        case .stop: return "Stop"
        }
    }

    /// The toolbar icon's SF Symbol name for an action (nil renders the
    /// `.start` affordance — see the file header's symbol note).
    static func symbolName(for action: Action?) -> String {
        switch action ?? .start {
        case .start: return "play"
        case .stop: return "stop"
        }
    }

    /// The derivation: the action the selection admits, or nil (button
    /// disabled) when no row admits either.
    static func action(for rows: [TorrentRow]) -> Action? {
        // Running torrent present -> the button stops it (bulk contract
        // absorbs the rows that do not need stopping).
        if rows.contains(where: { $0.state?.isActive == true }) {
            return .stop
        }
        // Nothing running, something startable (paused or stopped) ->
        // resume/re-add.
        if rows.contains(where: \.startEnabled) {
            return .start
        }
        // Empty selection, or every state unobserved: no action.
        return nil
    }
}