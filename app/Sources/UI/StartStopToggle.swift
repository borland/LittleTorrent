// LittleTorrent — app layer: the toolbar Start/Stop toggle's pure
// derivation — one button whose icon and action flip with the selection.
// TorrentListView.swift wires the button; no platform call lives here.
//
// The start step binds the same predicate the context menu's Start binds
// (`TorrentRow.startEnabled`) so the toolbar cannot drift from the menu.
// The stop step binds `TorrentState.isActive`, a STRICTER read than the
// menu's `stopEnabled` by design: `.paused` rows (legacy libraries only —
// the Pause feature is removed) are stopEnabled too, but such a
// selection reads "not started" — the play affordance is what the
// toggle should offer, and Stop remains in the context menu. The icon
// flips to stop exactly when something is RUNNING; bulk stop addresses
// the whole selection idempotently.
//
// Symbols are outline-weight to match the toolbar's other icons. The
// functions are total over `Action?`: the disabled button renders
// `.start`'s affordance — a neutral disabled "Start" is the honest
// reading with nothing addressable.

import Foundation

enum StartStopToggle {

    enum Action: Equatable {
        case start
        case stop
    }

    /// The toolbar tooltip / accessibility label; same words as the
    /// context menu's buttons.
    static func title(for action: Action?) -> String {
        switch action ?? .start {
        case .start: return "Start"
        case .stop: return "Stop"
        }
    }

    static func symbolName(for action: Action?) -> String {
        switch action ?? .start {
        case .start: return "play"
        case .stop: return "stop"
        }
    }

    /// nil (button disabled) when no row admits either action.
    static func action(for rows: [TorrentRow]) -> Action? {
        // Bulk stop addresses the whole selection; rows that do not need
        // it absorb it idempotently.
        if rows.contains(where: { $0.state?.isActive == true }) {
            return .stop
        }
        if rows.contains(where: \.startEnabled) {
            return .start
        }
        return nil
    }
}