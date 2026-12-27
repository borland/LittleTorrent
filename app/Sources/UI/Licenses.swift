// LittleTorrent — app layer: the licenses dialog's text loading.
//
// SOURCE-OF-TRUTH HOME: app/Resources/licenses-full.txt (repo), shipped
// into the app bundle via project.yml's `sources:` entry — XcodeGen routes
// NON-SOURCE files listed there into Copy Bundle Resources (it has NO
// target-level `resources:` key; 2.49.1 warns "Unknown key ... will be
// ignored"). The file is assembled from the vendored license texts
// VERBATIM — vendor/libtorrent/LICENSE (libtorrent's aggregated notices),
// vendor/libtorrent/deps/try_signal/LICENSE (compiled into the library;
// NOT covered by libtorrent's aggregated file), and LICENSE_1_0.txt from
// the pinned Boost 1.93.0 tarball root — never retyped. Re-assemble by
// hand only when a vendored component's version changes.
//
// LOADING SEAM: `LicensesText.load` is a pure function over a URL — the
// testable seam. HONEST FAILURE: a missing or unreadable resource yields
// nil, and the dialog says so explicitly — it NEVER renders an empty view
// claiming to be the licenses.
//
// The dialog is a .sheet on the settings window; the readonly rendering is
// ScrollView + Text (NOT TextEditor, which is an editor) with
// .textSelection(.enabled) for selectability. No new persisted field: the
// licenses are static bundle content.

import Foundation

/// The bundled licenses resource: name, URL resolution, and loading.
enum LicensesText {
    static let resourceName = "licenses-full"
    static let resourceExtension = "txt"

    /// The resource's URL in `bundle`, or nil when the bundle does not
    /// carry it (the honest-failure input for `load`).
    static func resourceURL(in bundle: Bundle) -> URL? {
        bundle.url(forResource: resourceName, withExtension: resourceExtension)
    }

    /// The licenses text, or nil when the resource is missing/unreadable.
    /// UTF-8: the source-of-truth file is ASCII throughout (license
    /// texts), so the encoding is a formality.
    static func load(from url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
    }

    /// The production path: the MAIN bundle's licenses text, or nil.
    static func bundledText() -> String? {
        guard let url = resourceURL(in: .main) else { return nil }
        return load(from: url)
    }
}