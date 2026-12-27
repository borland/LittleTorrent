import XCTest
@testable import LittleTorrent

// The pure classification half of DefaultHandlerRegistration (the
// settings button's logic).
//
// 🔴 These tests NEVER call `register()` — it mutates the user's REAL
// LaunchServices default-handler state. What's pinned here is the honest
// report logic: same bundle -> `.isDefault`, foreign bundle ->
// `.handledBy` its display name, no handler -> `.noHandler`, and a
// set-call error takes precedence over everything (the read-back is only
// meaningful if the ask landed).
//
// Mutation pin: classify compares standardizedFileURL PATHS, not URL
// identity — the fixtures are URL spellings (dot-segment, trailing-slash)
// that compare UNEQUAL to the plain form while denoting one bundle, the
// real read-back shape since the system's URL is never Bundle.main's.

final class DefaultHandlerRegistrationTests: XCTestCase {

    private let appURL = URL(fileURLWithPath: "/Applications/LittleTorrent.app")

    // MARK: classify — the honest report's core

    func testClassifySameBundleIsIsDefault() {
        // Two URL objects for the SAME bundle that are NOT `==` — the real
        // read-back shape: the system hands back its own URL object, never
        // Bundle.main's.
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
        // The ask failed: the read-back — even showing OUR bundle from a
        // stale earlier set — must NOT be reported as this call's success.
        // A real NSError with a known localizedDescription: classify
        // renders it verbatim, and a bare struct's description is
        // runtime-mangled and would pin nothing.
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
        // No .app suffix (defensive): the last path component stands in.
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
        // The built-plist pin lives in TorrentOpenRouterTests; this is the
        // code-side shape check.
        let identifier = DefaultHandlerRegistration.torrentContentTypeIdentifier
        XCTAssertTrue(identifier.hasPrefix("com.littorrent."),
                      "the exported UTI must carry the app's bundle-id "
                      + "prefix: \(identifier)")
        XCTAssertTrue(identifier.hasSuffix(".torrent"),
                      "the exported UTI must name the torrent kind: \(identifier)")
    }
}