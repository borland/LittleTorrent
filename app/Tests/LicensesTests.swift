import XCTest
@testable import LittleTorrent

// Licenses XCTest surface (licenses enhancement, 2026-12-27: root MIT
// LICENSE + a Settings "Licenses" sub-dialog showing the bundled
// licenses-full.txt).
//
// What is tested HERE, and what is proven ELSEWHERE (the split is
// deliberate):
//  1. `LicensesText.load` — the pure loader seam: an existing file reads
//     back verbatim; a MISSING url yields nil (the honest-failure path the
//     dialog renders as an explicit "could not be loaded" message — never
//     an empty view claiming to be the licenses).
//  2. The BUNDLE-RESOURCE CONTRACT, from inside the hosted app process:
//     `Bundle.main` IS the built LittleTorrent.app during the hosted run,
//     so `testBundledResourceExistsInAppBundle` + the signature-clause
//     tests prove licenses-full.txt shipped into Contents/Resources AND
//     carries the real texts (positive-evidence greps, not "looks right").
//     The same file is ALSO proven on disk via ls/plutil on the built
//     product (the gate's bundle proof) — this test proves the RUNTIME
//     side (the dialog's actual load path); the ls proof covers the
//     build-output side.
//  3. The signature-clause tests double as the SOURCE-OF-TRUTH structure
//     check: the bundled file is shipped byte-identical from
//     app/Resources/licenses-full.txt (project.yml `sources:` entry —
//     XcodeGen routes it into Copy Bundle Resources, no transformation),
//     so asserting the clauses against the BUNDLE asserts them against
//     the repo's source of truth.
//
// NOT tested here: the sheet's rendering (user-eyeball — TCC blocks UI
// automation; the house ceiling). The dialog vehicle (sheet) and the
// readonly reading (ScrollView + Text, not TextEditor) are documented in
// PreferencesView.swift / Licenses.swift.
//
// F12 discipline: no UserDefaults touches at all (the licenses carry NO
// persisted field — static bundle content); no engine, no resume dir.

final class LicensesTests: XCTestCase {

    // MARK: loader seam (pure)

    func testLoadReadsExistingFileVerbatim() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-licenses-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir,
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("licenses-full.txt")
        let contents = "MIT License\n\nCopyright (c) 2026 Orion Edwards\n"
        try contents.write(to: url, atomically: true, encoding: .utf8)

        XCTAssertEqual(LicensesText.load(from: url), contents,
                       "the loader must read the file back verbatim")
    }

    func testLoadReturnsNilForMissingFile() {
        // The honest-failure seam: a URL that does not exist yields nil —
        // the dialog turns nil into an explicit "could not be loaded"
        // message, never an empty view claiming to be the licenses.
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-licenses-missing-\(UUID().uuidString).txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        XCTAssertNil(LicensesText.load(from: missing))
    }

    // MARK: bundle-resource contract (hosted run: Bundle.main = the app)

    func testBundledResourceExistsInAppBundle() {
        // Positive control that Bundle.main is really the LittleTorrent APP
        // bundle here (otherwise the nil checks below would be vacuous):
        // the main bundle's executable must be LittleTorrent. (A bare
        // "has a CFBundleIdentifier" check would NOT prove this — the
        // XCTest runner bundle carries one too.)
        XCTAssertTrue(Bundle.main.executablePath?.hasSuffix("/LittleTorrent") ?? false,
                      "Bundle.main must be the LittleTorrent app bundle "
                      + "for this test to mean anything")
        let url = LicensesText.resourceURL(in: .main)
        XCTAssertNotNil(url,
                        "licenses-full.txt must ship in the app bundle "
                        + "(project.yml sources entry — XcodeGen routes it "
                        + "into Copy Bundle Resources)")
        if let url {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
    }

    func testBundledLicensesLoadThroughTheProductionSeam() {
        // The dialog's exact call path: bundledText() must return non-nil
        // non-empty text from the real bundle.
        let text = LicensesText.bundledText()
        XCTAssertNotNil(text, "LicensesText.bundledText() must load from the real bundle")
        XCTAssertFalse(text?.isEmpty ?? true)
    }

    // MARK: signature clauses (positive evidence — the real MIT text)

    /// The bundled text, loaded once for the clause assertions below.
    private func bundledLicensesOrFail() -> String {
        let text = LicensesText.bundledText()
        XCTAssertNotNil(text, "licenses-full.txt must be present and loadable")
        return text ?? ""
    }

    func testBundledLicensesContainOurMITLicense() {
        let text = bundledLicensesOrFail()
        // Every standard MIT clause, by its signature phrase (positive
        // evidence of completeness — not "looks right"):
        //  1. the title + the copyright line (owned by Orion Edwards),
        //  2. the permission grant,
        //  3. the copyright-notice + permission-notice inclusion requirement,
        //  4. the "AS IS" warranty disclaimer.
        XCTAssertTrue(text.contains("MIT License"))
        XCTAssertTrue(text.contains("Copyright (c) 2026 Orion Edwards"))
        XCTAssertTrue(text.contains("Permission is hereby granted, free of charge"))
        XCTAssertTrue(text.contains("to use, copy, modify, merge, publish, "
            + "distribute, sublicense, and/or sell"))
        XCTAssertTrue(text.contains("The above copyright notice and this "
            + "permission notice shall be included in all"))
        XCTAssertTrue(text.contains("THE SOFTWARE IS PROVIDED \"AS IS\", "
            + "WITHOUT WARRANTY OF ANY KIND"))
        XCTAssertTrue(text.contains("WITHOUT WARRANTY OF ANY KIND, EXPRESS OR"))
    }

    func testBundledLicensesContainLibtorrentNotices() {
        let text = bundledLicensesOrFail()
        // libtorrent's aggregated notices file (vendor/libtorrent/LICENSE)
        // verbatim: the BSD 3-Clause base, plus the bundled-component
        // notices. nm on the shipped archive: puff and ed25519 ARE
        // compiled into it (T symbols); the bundled SHA-1/SHA-256
        // implementations are #if-guarded OUT on Apple builds (CommonCrypto
        // provides the hashes — hasher.cpp.o references CC_SHA1_*/
        // CC_SHA256_*), and route.h is a header. The aggregated LICENSE is
        // still the right file to ship: it is the strict superset of the
        // BSD-only COPYING (the two differ at exactly one line, clause 3)
        // and upstream's distribution notices file.
        XCTAssertTrue(text.contains("libtorrent"))
        XCTAssertTrue(text.contains("Copyright (c) 2003-2020, Arvid Norberg"))
        XCTAssertTrue(text.contains("Redistribution and use in source and binary forms"))
        // NOTE: the aggregated LICENSE file's BSD clause 3 says "Neither
        // the name of THE AUTHOR" — the "Rasterbar Software" wording exists
        // only in the BSD-only COPYING (the two files differ at exactly
        // this line; verified by diff). Assert the shipped file's actual
        // wording — the mutation run caught this (2026-12-27).
        XCTAssertTrue(text.contains("Neither the name of the author nor the names of its"))
        XCTAssertTrue(text.contains("ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE"))
        // The aggregated component notices (present in LICENSE, NOT in the
        // BSD-only COPYING — proves the richer file is what shipped):
        XCTAssertTrue(text.contains("puff.c"))
        XCTAssertTrue(text.contains("ed25519"))
        XCTAssertTrue(text.contains("SHA-1 in C"))
    }

    func testBundledLicensesContainTrySignalNotices() {
        let text = bundledLicensesOrFail()
        // try_signal — libtorrent's vendored signal-handling dependency
        // (vendor/libtorrent/deps/try_signal), COMPILED INTO the shipped
        // archive (try_signal.cpp.o defines the sig::detail symbols;
        // mmap_storage.cpp.o instantiates sig::try_signal). Its BSD 3-
        // Clause notice is NOT part of libtorrent's aggregated LICENSE —
        // it ships as its own section, verbatim from its own LICENSE
        // file. The copyright + clause-3 assertions are unique to that
        // file (libtorrent's base clause 3 says "the author"; route.h's
        // says "the University").
        XCTAssertTrue(text.contains("try_signal"))
        XCTAssertTrue(text.contains("Copyright (c) 2016, Arvid Norberg"))
        XCTAssertTrue(text.contains("Neither the name of the copyright holder "
            + "nor the names of its"))
        XCTAssertTrue(text.contains("Redistribution and use in source and binary forms"))
    }

    func testBundledLicensesContainBoostBSL() {
        let text = bundledLicensesOrFail()
        // Boost Software License 1.0, verbatim from the pinned 1.93.0
        // tarball's LICENSE_1_0.txt (the extracted vendor/boost/ tree
        // carries NO license file — vendor-boost.sh extracts only the
        // boost/ subtree).
        // The section header is the unique anchor: the BSL title line
        // ALSO occurs inside libtorrent's bindings/python notice, so the
        // clause assertions are pinned to AFTER the header — deleting
        // the Boost section must fail this test (otherwise it would pass
        // off libtorrent's embedded copy).
        guard let boostHeader = text.range(of: "Boost C++ Libraries") else {
            return XCTFail("Boost section header missing — the Boost section must ship")
        }
        let afterHeader = text[boostHeader.upperBound...]
        XCTAssertTrue(afterHeader.contains("Boost Software License - Version 1.0"))
        XCTAssertTrue(afterHeader.contains("must be included in all copies of the "
            + "Software, in whole or in part"))
        XCTAssertTrue(afterHeader.contains("THE SOFTWARE IS PROVIDED \"AS IS\", "
            + "WITHOUT WARRANTY OF ANY KIND, EXPRESS OR"))
    }

    func testBundledLicensesOrderOursThenComponents() {
        let text = bundledLicensesOrFail()
        // Structure: our MIT first, then libtorrent, then try_signal
        // (libtorrent's vendored dependency), then Boost (the source-of-
        // truth file's documented order). The Boost anchor is the section
        // HEADER, not the BSL title line — the title also occurs inside
        // libtorrent's bindings/python notice, which would resolve the
        // anchor into the WRONG section (and pass even with the Boost
        // section deleted).
        guard let mitRange = text.range(of: "Copyright (c) 2026 Orion Edwards"),
              let ltRange = text.range(of: "Copyright (c) 2003-2020, Arvid Norberg"),
              let trySignalRange = text.range(of: "Copyright (c) 2016, Arvid Norberg"),
              let boostRange = text.range(of: "Boost C++ Libraries")
        else {
            return XCTFail("signature headers missing — covered by the tests above")
        }
        XCTAssertLessThan(mitRange.lowerBound, ltRange.lowerBound)
        XCTAssertLessThan(ltRange.lowerBound, trySignalRange.lowerBound)
        XCTAssertLessThan(trySignalRange.lowerBound, boostRange.lowerBound)
    }
}