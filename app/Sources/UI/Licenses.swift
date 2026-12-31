// LittleTorrent — app layer: the licenses dialog's text loading.
//
// Source of truth: app/Resources/licenses-full.txt, assembled VERBATIM
// from the vendored license texts (libtorrent LICENSE, try_signal
// LICENSE — not covered by libtorrent's aggregated file — and Boost's
// LICENSE_1_0.txt). Never retyped; re-assemble by hand only when a
// vendored component's version changes.
//
// Honest failure: a missing/unreadable resource yields nil and the
// dialog says so — never an empty view claiming to be the licenses.

import Foundation

enum LicensesText {
    static let resourceName = "licenses-full"
    static let resourceExtension = "txt"

    static func resourceURL(in bundle: Bundle) -> URL? {
        bundle.url(forResource: resourceName, withExtension: resourceExtension)
    }

    static func load(from url: URL) -> String? {
        try? String(contentsOf: url, encoding: .utf8)
    }

    static func bundledText() -> String? {
        guard let url = resourceURL(in: .main) else { return nil }
        return load(from: url)
    }
}