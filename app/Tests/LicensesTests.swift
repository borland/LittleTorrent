import XCTest
@testable import LittleTorrent

// Licenses: the pure loader seam and the bundle-resource contract.
//
// The hosted run's `Bundle.main` IS the built LittleTorrent.app, so the
// bundle tests prove the RUNTIME side (the dialog's actual load path);
// the build-output side is proven separately by the gate's ls/plutil
// checks. The bundled file ships byte-identical from
// app/Resources/licenses-full.txt (XcodeGen routes it into Copy Bundle
// Resources, no transformation), so asserting the signature clauses
// against the BUNDLE asserts them against the repo's source of truth.
//
// NOT tested here: the sheet's rendering (user-eyeball — TCC blocks UI
// automation).
//
// Test isolation: no UserDefaults touches at all — the licenses carry no
// persisted field, no engine, no resume dir.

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
        // The honest-failure seam: the dialog turns nil into an explicit
        // "could not be loaded" message — never an empty view claiming to
        // be the licenses.
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-licenses-missing-\(UUID().uuidString).txt")
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        XCTAssertNil(LicensesText.load(from: missing))
    }

    // MARK: bundle-resource contract (hosted run: Bundle.main = the app)

    func testBundledResourceExistsInAppBundle() {
        // Positive control that Bundle.main is really the APP bundle —
        // otherwise the checks below are vacuous. A bare
        // CFBundleIdentifier check would NOT prove it; the XCTest runner
        // bundle carries one too.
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
        let text = LicensesText.bundledText()
        XCTAssertNotNil(text, "LicensesText.bundledText() must load from the real bundle")
        XCTAssertFalse(text?.isEmpty ?? true)
    }

    // MARK: signature clauses (positive evidence — the real MIT text)

    private func bundledLicensesOrFail() -> String {
        let text = LicensesText.bundledText()
        XCTAssertNotNil(text, "licenses-full.txt must be present and loadable")
        return text ?? ""
    }

    func testBundledLicensesContainOurMITLicense() {
        let text = bundledLicensesOrFail()
        // Every standard MIT clause, by its signature phrase — positive
        // evidence of completeness, not "looks right".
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
        // verbatim. puff and ed25519 ARE compiled into the shipped archive
        // (nm: T symbols); the bundled SHA-1/SHA-256 implementations are
        // guarded OUT on Apple builds (CommonCrypto provides the hashes).
        // The aggregated LICENSE is still the right file to ship — a
        // strict superset of the BSD-only COPYING (the two differ at
        // exactly one line, clause 3).
        XCTAssertTrue(text.contains("libtorrent"))
        XCTAssertTrue(text.contains("Copyright (c) 2003-2020, Arvid Norberg"))
        XCTAssertTrue(text.contains("Redistribution and use in source and binary forms"))
        // NOTE: the aggregated LICENSE's clause 3 says "Neither the name
        // of THE AUTHOR" — the "Rasterbar Software" wording exists only in
        // the BSD-only COPYING. Assert the shipped file's actual wording.
        XCTAssertTrue(text.contains("Neither the name of the author nor the names of its"))
        XCTAssertTrue(text.contains("ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE"))
        // Component notices: present in LICENSE, NOT in the BSD-only
        // COPYING — proves the richer file is what shipped.
        XCTAssertTrue(text.contains("puff.c"))
        XCTAssertTrue(text.contains("ed25519"))
        XCTAssertTrue(text.contains("SHA-1 in C"))
    }

    func testBundledLicensesContainTrySignalNotices() {
        let text = bundledLicensesOrFail()
        // try_signal — libtorrent's vendored signal-handling dependency,
        // compiled into the shipped archive. Its BSD notice is NOT part of
        // libtorrent's aggregated LICENSE; it ships as its own section.
        // The copyright + clause-3 wording here is unique to its own
        // LICENSE file.
        XCTAssertTrue(text.contains("try_signal"))
        XCTAssertTrue(text.contains("Copyright (c) 2016, Arvid Norberg"))
        XCTAssertTrue(text.contains("Neither the name of the copyright holder "
            + "nor the names of its"))
        XCTAssertTrue(text.contains("Redistribution and use in source and binary forms"))
    }

    func testBundledLicensesContainBoostBSL() {
        let text = bundledLicensesOrFail()
        // BSL 1.0, verbatim from the pinned 1.93.0 tarball's
        // LICENSE_1_0.txt (vendor-boost.sh extracts only the boost/
        // subtree — the tree carries no license file).
        // The section header is the anchor because the BSL title line
        // ALSO occurs inside libtorrent's bindings/python notice —
        // pinning to AFTER the header means deleting the Boost section
        // fails this test instead of passing off libtorrent's copy.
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
        // Order: ours, libtorrent, try_signal, Boost. The Boost anchor is
        // the section HEADER, not the BSL title — the title also occurs
        // inside libtorrent's python notice, which would anchor into the
        // WRONG section.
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