import XCTest
@testable import LittleTorrent

// Default-handler requirement XCTest surface: the PURE classification
// half of DefaultHandlerRegistration (the settings button's logic).
//
// 🔴 These tests NEVER call `register()` — it mutates the user's REAL
// LaunchServices default-handler state (the whole point of the button).
// The live set-and-read-back behavior is proven interactively (the
// requirement's verification transcript), not here. What IS pinned here
// is the honest-report logic that turns a read-back into an outcome:
// the same bundle is `.isDefault`, a foreign bundle is `.handledBy` its
// display name, no handler is `.noHandler`, and a set-call error takes
// precedence over everything (the read-back is only meaningful if the
// ask landed).
//
// Mutation notes: `classify` comparing standardizedFileURL PATHS (not
// URL identity) is pinned by testClassifyComparesBundlePathsNotURLIdentity
// — a `==`-on-URLs mutation fails it: the fixtures are URL spellings
// (dot-segment, trailing-slash) verified empirically 2026-12-26 to be
// UNEQUAL to the plain form while denoting one bundle — the real-world
// shape, since the system's read-back URL is never Bundle.main's object.

final class DefaultHandlerRegistrationTests: XCTestCase {

    private let appURL = URL(fileURLWithPath: "/Applications/LittleTorrent.app")

    // MARK: classify — the honest report's core

    func testClassifySameBundleIsIsDefault() {
        // Two URL objects for the SAME bundle that are NOT `==` (verified
        // empirically 2026-12-26: a dot-segment spelling and a
        // trailing-slash spelling both compare UNEQUAL to the plain form
        // while denoting the same path) — the real read-back shape: the
        // system hands back its own URL object, never Bundle.main's.
        let dotSegment = URL(fileURLWithPath: "/Applications/./LittleTorrent.app")
        let trailingSlash = URL(fileURLWithPath: "/Applications/LittleTorrent.app/")
        XCTAssertFalse(dotSegment == appURL && trailingSlash == appURL,
                       "the fixture depends on these spellings comparing "
                       + "UNEQUAL to the plain form — if this ever fails "
                       + "the mutation-pin below is void")
        for handler in [dotSegment, trailingSlash] {
            XCTAssertEqual(
                DefaultHandlerRegistration.classify(
                    handler: handler, setError: nil, appURL: appURL),
                .isDefault,
                "every spelling of the same bundle must classify as "
                + ".isDefault (standardizedFileURL path comparison)")
        }
    }

    func testClassifyComparesBundlePathsNotURLIdentity() {
        // The mutation pin named in the file header: classify compares
        // standardizedFileURL PATHS, so URL spellings that are `!=` yet
        // denote one bundle still land on .isDefault. A mutation to
        // `handler == appURL` FAILS this test (the fixtures are unequal
        // by construction — asserted in the test above).
        let dotSegment = URL(fileURLWithPath: "/Applications/./LittleTorrent.app")
        XCTAssertNotEqual(dotSegment, appURL,
                          "fixture premise: unequal URL objects, one bundle")
        XCTAssertEqual(
            DefaultHandlerRegistration.classify(
                handler: dotSegment, setError: nil, appURL: appURL),
            .isDefault,
            "path comparison (standardized) must see through URL-object "
            + "spelling differences of one bundle")
    }

    func testClassifyForeignBundleIsHandledByItsDisplayName() {
        let canopy = URL(fileURLWithPath: "/Users/someone/PersonalDev/Canopy.app")
        XCTAssertEqual(
            DefaultHandlerRegistration.classify(
                handler: canopy, setError: nil, appURL: appURL),
            .handledBy("Canopy"),
            "a foreign handler must be reported by its Finder display name "
            + "(filename without .app) — never claimed as ours")
    }

    func testClassifyNoHandler() {
        XCTAssertEqual(
            DefaultHandlerRegistration.classify(
                handler: nil, setError: nil, appURL: appURL),
            .noHandler)
    }

    func testClassifySetErrorTakesPrecedence() {
        // The ask failed: the read-back (even showing OUR bundle — a
        // stale default from an earlier manual set) must NOT be reported
        // as this call's success. The failure is the truth of THIS call.
        // A real NSError with a KNOWN localizedDescription — the
        // classify contract renders `setError.localizedDescription`
        // verbatim (the SDK's NSError is exactly that shape in
        // production); a bare struct's description is runtime-mangled
        // and would pin nothing.
        let boom = NSError(
            domain: "lt-xctest", code: 42,
            userInfo: [NSLocalizedDescriptionKey: "consent declined"])
        if case .failed(let message) = DefaultHandlerRegistration.classify(
            handler: appURL, setError: boom, appURL: appURL) {
            XCTAssertEqual(message, "consent declined",
                           "the .failed payload is the error's "
                           + "localizedDescription, verbatim")
        } else {
            XCTFail("a set-call error must surface as .failed regardless of "
                + "the read-back — the report never claims more than the "
                + "call did")
        }
        // And the no-handler case with an error is still .failed.
        guard case .failed = DefaultHandlerRegistration.classify(
            handler: nil, setError: boom, appURL: appURL) else {
            return XCTFail("error precedence must hold even with no handler")
        }
    }

    // MARK: displayName

    func testDisplayNameStripsTheAppSuffix() {
        XCTAssertEqual(
            DefaultHandlerRegistration.displayName(
                of: URL(fileURLWithPath: "/Applications/LittleTorrent.app")),
            "LittleTorrent")
        // A bundle URL without the suffix (defensive): the last path
        // component stands in — never an empty string.
        XCTAssertEqual(
            DefaultHandlerRegistration.displayName(
                of: URL(fileURLWithPath: "/Applications/LittleTorrent")),
            "LittleTorrent")
    }

    // MARK: The report's headline

    func testReportIsFullyDefaultOnlyWhenBothKindsAre() {
        let both = DefaultHandlerReport(magnet: .isDefault, torrentFile: .isDefault)
        XCTAssertTrue(both.isFullyDefault)
        XCTAssertFalse(
            DefaultHandlerReport(magnet: .isDefault,
                                 torrentFile: .handledBy("Canopy")).isFullyDefault)
        XCTAssertFalse(
            DefaultHandlerReport(magnet: .noHandler,
                                 torrentFile: .failed("x")).isFullyDefault,
            "the headline is derived from the READ-BACK — any kind that is "
            + "not confirmed .isDefault keeps the headline honest")
    }

    // MARK: The constants the built bundle must carry

    func testTorrentContentTypeIdentifierIsAValidUTIShape() {
        // Reverse-DNS shape pin (the project.yml export uses the same
        // string — the built-plist pin lives in
        // TorrentOpenRouterTests.testHostAppBundleDeclaresMagnetScheme-
        // AndTorrentDocumentType; this is the code-side shape check).
        let identifier = DefaultHandlerRegistration.torrentContentTypeIdentifier
        XCTAssertTrue(identifier.hasPrefix("com.littorrent."),
                      "the exported UTI must carry the app's bundle-id "
                      + "prefix: \(identifier)")
        XCTAssertTrue(identifier.hasSuffix(".torrent"),
                      "the exported UTI must name the torrent kind: \(identifier)")
    }
}