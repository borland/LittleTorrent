// LittleTorrent — app layer: presentation color contracts.
//
// Boundary discipline: app/Sources/UI/ — names only SwiftUI and the pure
// value types beside it; no bridge, no engine.
//
// The app accent — the user's teal/green, light #0E8F7B / dark #25C7A8 —
// lives in the asset catalog as `AccentColor.colorset`, an Any (light) +
// Dark appearance pair in sRGB. WHY the catalog and not a code-side Color:
// the catalog is the platform-native way to express an appearance-adaptive
// color (actool compiles it into Assets.car; the system resolves the right
// appearance at draw time with no colorScheme plumbing in views).
// `ThemeTests` pins the exact hex components and proves the name RESOLVES
// at runtime — a string-based catalog lookup fails silently.
//
// Application point: `.tint(Theme.accent)` on the MAIN window's scene
// content (LittleTorrentApp.swift). `.tint` is a VIEW modifier — there is
// no scene- or app-level accent API in SwiftUI — so the main scene is
// where it is applied; the Properties and Settings scenes keep the system
// accent (a deliberate scope limit — extending it is a one-line `.tint`
// per scene).

import SwiftUI

/// The app's presentation color contracts: the brand accent and the
/// resolution of `PillTint` (StatusPill.swift's pure tint vocabulary) to
/// SwiftUI colors. Pure naming/resolution only — no layout, no engine.
enum Theme {
    /// The asset-catalog name of the app accent — the single string both
    /// the scene tint and the downloading pill (via `PillTint.accent`)
    /// resolve through, so a rename drifts in exactly one place.
    static let accentColorName = "AccentColor"

    /// The app accent color (light #0E8F7B, dark #25C7A8), resolved from
    /// the asset catalog at draw time. String-based lookup: if the catalog
    /// set were ever missing, SwiftUI would silently fall back.
    static var accent: Color { Color(Theme.accentColorName) }
}

extension PillTint {
    /// Resolve the pure tint vocabulary to a SwiftUI color. `.accent` is
    /// the brand teal from the asset catalog; `.green`/`.secondary` are the
    /// system semantic colors — the honest mapping for seeding-green /
    /// paused-secondary, appearance-adaptive for free.
    var color: Color {
        switch self {
        case .accent: return Theme.accent
        case .green: return .green
        case .secondary: return .secondary
        }
    }
}