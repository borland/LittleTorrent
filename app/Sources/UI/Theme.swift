// LittleTorrent — app layer: presentation color contracts.
//
// The app accent lives in the asset catalog as `AccentColor.colorset`
// (light #0E8F7B / dark #25C7A8): the catalog is the platform-native way
// to express an appearance-adaptive color, resolved at draw time with no
// colorScheme plumbing in views.
//
// `.tint` is a VIEW modifier — SwiftUI has no scene- or app-level accent
// API — so the tint is applied on the main window's scene content; the
// Properties and Settings scenes keep the system accent (deliberate).

import SwiftUI

enum Theme {
    /// The single string both the scene tint and the downloading pill
    /// resolve through, so a rename drifts in exactly one place.
    static let accentColorName = "AccentColor"

    /// String-based lookup: if the catalog set were missing, SwiftUI
    /// would silently fall back.
    static var accent: Color { Color(Theme.accentColorName) }

    // Selected-row variants. The List paints a selected row's background
    // dark blue in BOTH appearances, and explicit colors do NOT adapt
    // there the way adaptive text does. These are brighter than the
    // accent's light and dark appearances, keeping row content legible
    // on that background.

    /// Selected-row accent: #8AEFE0. Luminance 0.85 — a clear margin over
    /// the dark appearance's 0.64 on the dark blue selection fill.
    static let selectedAccent = Color(
        red: 0x8A / 255.0, green: 0xEF / 255.0, blue: 0xE0 / 255.0)
    /// Selected-row green: #4FE07F.
    static let selectedGreen = Color(
        red: 0x4F / 255.0, green: 0xE0 / 255.0, blue: 0x7F / 255.0)
    /// Selected-row secondary: #E6EBF2. `.secondary` is adaptive text and
    /// goes too dim on the selection fill, so paused pills get a near-white.
    static let selectedSecondary = Color(
        red: 0xE6 / 255.0, green: 0xEB / 255.0, blue: 0xF2 / 255.0)
}

extension PillTint {
    var color: Color {
        switch self {
        case .accent: return Theme.accent
        case .green: return .green
        case .secondary: return .secondary
        }
    }

    /// The selected-row variant of `color`: brighter where the tint is
    /// explicit, so the pill stays legible on the dark blue selection
    /// background. `.secondary` gets a near-white — as adaptive text it
    /// stays too dim against that fill.
    var selectedColor: Color {
        switch self {
        case .accent: return Theme.selectedAccent
        case .green: return Theme.selectedGreen
        case .secondary: return Theme.selectedSecondary
        }
    }
}