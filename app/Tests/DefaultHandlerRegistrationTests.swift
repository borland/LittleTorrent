import XCTest
@testable import LittleTorrent

// These tests never call register() — it mutates the user's real
// LaunchServices state. Only classify/displayName/report logic is pinned:
// same bundle -> .isDefault, foreign -> .handledBy its display name, no
// handler -> .noHandler, and a set-call error outranks everything.

final class DefaultHandlerRegistrationTests: XCTestCase {

    private let appURL = URL(fileURLWithPath: "/Applications/LittleTorrent.app")

    // MARK: classify

    func testClassifySameBundleIsIsDefault() {
        // Dot-segment and trailing-slash spellings are not == the plain form
        // yet denote the same bundle — the read-back shape in the wild.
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
        // A failed ask means the read-back (even a stale one showing our
        // bundle) must not be reported as this call's success. NSError is
        // used because classify renders its localizedDescription verbatim.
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
        XCTAssertEqual(
            DefaultHandlerRegistration.displayName(
                of: URL(fileURLWithPath: "/Applications/LittleTorrent")),
            "LittleTorrent")
    }

    // MARK: report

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

    func testTorrentContentTypeIdentifierIsAValidUTIShape() {
        // The built-plist check lives in TorrentOpenRouterTests.
        let identifier = DefaultHandlerRegistration.torrentContentTypeIdentifier
        XCTAssertTrue(identifier.hasPrefix("com.littorrent."),
                      "the exported UTI must carry the app's bundle-id "
                      + "prefix: \(identifier)")
        XCTAssertTrue(identifier.hasSuffix(".torrent"),
                      "the exported UTI must name the torrent kind: \(identifier)")
    }
}