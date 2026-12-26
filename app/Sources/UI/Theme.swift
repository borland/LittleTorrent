// LittleTorrent — app layer: presentation color contracts (Minor Aesthetics
// accent requirement, improvements.md 2026-12-27).
//
// Boundary discipline (2a-Q1(a)): app/Sources/UI/ — names only SwiftUI and
// the pure value types beside it; no bridge, no engine.
//
// The app accent — the user's teal/green, light #0E8F7B / dark #25C7A8 —
// lives in the asset catalog as `AccentColor.colorset`
// (app/Assets.xcassets/AccentColor.colorset/Contents.json), an Any (light) +
// Dark appearance pair in sRGB. WHY the catalog and not a code-side Color:
// the catalog is the platform-native way to express an appearance-adaptive
// color (actool compiles it into Assets.car; the system resolves the right
// appearance at draw time with no colorScheme plumbing in views), and the
// exact hex components are pinned against the catalog's Contents.json by
// `ThemeTests` (round(component * 255) == the exact byte value — no
// approximation). `ThemeTests` also proves the name RESOLVES at runtime
// (NSColor(named:) non-nil in the hosted app process) — the silent-failure
// mode of a string-based catalog lookup.
//
// Application point (documented decision): `.tint(Theme.accent)` on the
// MAIN window's scene content (LittleTorrentApp.swift). `.tint` is a VIEW
// modifier — there is no scene- or app-level accent API in SwiftUI — so the
// main scene is where it is applied; the Properties and Settings scenes keep
// the system accent (a deliberate scope limit, recorded as a user-eyeball
// residual — extending it is a one-line `.tint` per scene).

import SwiftUI

/// The app's presentation color contracts: the brand accent and the
/// resolution of `PillTint` (StatusPill.swift's pure tint vocabulary) to
/// SwiftUI colors. Pure naming/resolution only — no layout, no engine.
enum Theme {
    /// The asset-catalog name of the app accent color. The single string
    /// both the scene tint (LittleTorrentApp.swift) and the downloading
    /// pill (via `PillTint.accent`) resolve through — ONE name, so a rename
    /// drifts in exactly one place. `ThemeTests` pins the name AND the
    /// catalog set's exact hex components.
    static let accentColorName = "AccentColor"

    /// The app accent color (light #0E8F7B, dark #25C7A8), resolved from
    /// the asset catalog at draw time. String-based lookup: if the catalog
    /// set were ever missing, SwiftUI would silently fall back — that is
    /// why `ThemeTests` proves the resolution non-nil in the hosted app.
    static var accent: Color { Color(Theme.accentColorName) }
}

extension PillTint {
    /// Resolve the pure tint vocabulary to a SwiftUI color. `.accent` is
    /// the brand teal from the asset catalog; `.green`/`.secondary` are the
    /// system semantic colors (the user's pill spec names them generically —
    /// seeding green, paused secondary — so the system colors are the
    /// honest mapping, appearance-adaptive for free).
    var color: Color {
        switch self {
        case .accent: return Theme.accent
        case .green: return .green
        case .secondary: return .secondary
        }
    }
}