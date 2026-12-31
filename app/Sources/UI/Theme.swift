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
}

extension PillTint {
    var color: Color {
        switch self {
        case .accent: return Theme.accent
        case .green: return .green
        case .secondary: return .secondary
        }
    }
}