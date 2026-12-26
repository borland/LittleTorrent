// LittleTorrent — app layer: the licenses dialog's text loading (licenses
// enhancement, 2026-12-27 — user instruction: MIT LICENSE at the repo root
// plus a Settings "Licenses" button opening a sub-dialog with a big
// scrollable readonly text view of our license + included components').
//
// SOURCE-OF-TRUTH HOME: app/Resources/licenses-full.txt (repo), shipped
// into the app bundle under the user's chosen name via project.yml's
// `sources:` entry — XcodeGen routes NON-SOURCE files listed there into
// Copy Bundle Resources (it has NO target-level `resources:` key; 2.49.1
// warns "Unknown key ... will be ignored"). The SSOT — see the audit
// comment there for WHAT is in the file and why: libtorrent + try_signal
// + Boost INCLUDED with evidence; CMake/XcodeGen/CommonCrypto/system
// frameworks EXCLUDED with rationale.
// The file is assembled from the vendored license texts VERBATIM —
// vendor/libtorrent/LICENSE (libtorrent's aggregated notices: BSD 3-Clause
// base + puff.c / bindings-python BSL / ed25519 / SHA-1 / route.h /
// SHA-256), vendor/libtorrent/deps/try_signal/LICENSE (BSD 3-Clause —
// compiled into the library; NOT covered by libtorrent's aggregated
// file), and LICENSE_1_0.txt from the pinned Boost 1.93.0 tarball root —
// never retyped. Re-assemble by hand only when a vendored component's
// version changes.
//
// LOADING SEAM: `LicensesText.load` is a pure function over a URL — the
// testable seam (LicensesTests drives it with real temp files, a missing
// URL, and the hosted app bundle itself). HONEST FAILURE: a missing or
// unreadable resource yields nil, and the dialog (PreferencesView's
// LicensesSheet) says so explicitly — it NEVER renders an empty view
// claiming to be the licenses.
//
// The dialog's vehicle is a .sheet on the settings window (house pattern:
// the default-handler result uses sheets — "sub-dialog" reads naturally
// as a sheet); the readonly rendering is ScrollView + Text (NOT TextEditor,
// which is an editor) with .textSelection(.enabled) for selectability.
// No new persisted field: the licenses are static bundle content, so the
// merge-on-write preferences ownership discipline is untouched.

import Foundation

/// The bundled licenses resource: name, URL resolution, and loading.
enum LicensesText {
    /// The bundle resource's base name (the user's chosen name:
    /// "licenses-full.txt" inside the app bundle).
    static let resourceName = "licenses-full"
    static let resourceExtension = "txt"

    /// The resource's URL in `bundle`, or nil when the bundle does not
    /// carry it (the honest-failure input for `load`).
    static func resourceURL(in bundle: Bundle) -> URL? {
        bundle.url(forResource: resourceName, withExtension: resourceExtension)
    }

    /// The licenses text, or nil when the resource is missing/unreadable.
    /// Pure over the URL — the seam LicensesTests pins (existing file,
    /// missing file, and the real bundle resource). UTF-8: the source-of-
    /// truth file is ASCII throughout (license texts), so the encoding is
    /// a formality, but stated explicitly.
    static func load(from url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
    }

    /// The production path: the MAIN bundle's licenses text, or nil.
    static func bundledText() -> String? {
        guard let url = resourceURL(in: .main) else { return nil }
        return load(from: url)
    }
}