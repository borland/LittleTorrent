import XCTest
@testable import LittleTorrent

// Default-handler requirement XCTest surface: the LaunchServices
// open-item router (TorrentOpenRouter.swift) — the app side of "the app
// handles magnet links and .torrent files". Driven against the in-memory
// FakeEngine with EVERY external effect injected (the D6 discipline the
// router's seams exist for): no libtorrent, no bridge, no window, no
// NSOpenPanel, no NSAlert — a test can never present a real panel.
//
// Coverage map (the router's documented edge-case table, one test each):
//  - classification: magnet / .torrent (case-insensitive extension) /
//    ignored (foreign schemes, non-.torrent files, non-file URLs);
//  - a magnet item lands in the session with the RESOLVED save path;
//  - a .torrent item lands with its file bytes;
//  - ignored items add nothing; multiple items process in order;
//  - an engine-rejected add surfaces through the error presenter and
//    creates no row (the view model's contract, inherited);
//  - an unreadable .torrent file surfaces and does not stop the batch;
//  - a cancelled save-folder choice skips the item silently;
//  - a failed bootstrap surfaces ONE error for the batch, adds nothing;
//  - the host app bundle's Info.plist actually declares the magnet
//    scheme and the .torrent document type the router/registration key
//    on (the hosted run's Bundle.main IS the app — the declaration is
//    project.yml's, and this test is the rename-proof pin for both
//    string constants in the code).

final class TorrentOpenRouterTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-openrouter-\(UUID().uuidString)",
                                   isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: Harness

    /// A router over a FakeEngine-backed view model with every seam
    /// injected: the save folder is always `savePath` (never a panel),
    /// and the error presenter RECORDS (never alerts). The view model AND
    /// the recording box are returned — the row-level and error
    /// assertions read them AFTER `process` runs (🔴 the box, not a
    /// snapshot of its contents: a `[String]` snapshot taken at return
    /// time is always empty — the first revision of this harness had
    /// exactly that bug, and the vacuous `isEmpty` assertions passed).
    @MainActor
    private func makeRouter(
        engine: FakeEngine,
        savePath: URL = URL(fileURLWithPath: "/tmp/lt-xctest-openrouter-save")
    ) async -> (router: TorrentOpenRouter, model: TorrentListViewModel,
                errors: ErrorBox) {
        let box = ErrorBox()
        // No `await` on the two inits: both are SYNCHRONOUS @MainActor
        // inits and this harness is itself @MainActor — an await here is
        // an unnecessary-effect-marker warning (the Swift-6-mode error
        // the compiler flags), not a hop.
        let model = TorrentListViewModel(engine: engine, savePath: savePath)
        let router = TorrentOpenRouter(
            viewModelProvider: { model },
            saveFolderResolver: { savePath },
            errorPresenter: { box.record($0) })
        return (router, model, box)
    }

    /// The error presenter's recording sink (the closure captures it).
    private final class ErrorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func record(_ message: String) {
            lock.lock(); stored.append(message); lock.unlock()
        }
        var errors: [String] {
            lock.lock(); defer { lock.unlock() }
            return stored
        }
    }

    // MARK: Classification (pure)

    func testMagnetURLsClassifyAsMagnet() {
        let link = "magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84"
        guard let url = URL(string: link) else {
            return XCTFail("fixture magnet URL did not parse")
        }
        XCTAssertEqual(TorrentOpenRouter.kind(for: url),
                       .magnet(link: link),
                       "a magnet: URL must classify as the magnet kind with "
                       + "its absolute-string form as the add input")
    }

    func testMagnetSchemeCompareIsCaseInsensitive() {
        // URL schemes are case-insensitive (RFC 3986). Whatever case
        // NSURL preserves/normalizes, the router's compare must land on
        // .magnet — this is the pin for that discipline.
        guard let url = URL(string: "MAGNET:?xt=urn:btih:abc") else {
            return XCTFail("fixture URL did not parse")
        }
        guard case .magnet = TorrentOpenRouter.kind(for: url) else {
            return XCTFail("MAGNET: must classify as .magnet, got "
                + "\(TorrentOpenRouter.kind(for: url))")
        }
    }

    func testTorrentFileURLsClassifyAsTorrentFile() throws {
        let url = tempDir.appendingPathComponent("fixture.TORRENT")
        try Data("bytes".utf8).write(to: url)
        XCTAssertEqual(TorrentOpenRouter.kind(for: url), .torrentFile(url),
                       "a .torrent file URL (extension case-insensitive) must "
                       + "classify as the torrentFile kind carrying the URL")
    }

    func testOtherURLsAreIgnored() {
        let ignored: [URL] = [
            // Foreign scheme — never the app's to handle.
            URL(string: "https://example.org/a.torrent")!,
            URL(string: "ftp://example.org/file.torrent")!,
            // A file URL whose extension is NOT .torrent.
            tempDir.appendingPathComponent("notes.txt"),
            // No extension at all.
            tempDir.appendingPathComponent("README"),
        ]
        for url in ignored {
            XCTAssertEqual(TorrentOpenRouter.kind(for: url), .ignored,
                           "expected \(url) to be ignored silently")
        }
    }

    // MARK: Routing through the session

    func testMagnetItemLandsInTheSessionWithTheResolvedSavePath() async {
        let engine = FakeEngine()
        let savePath = URL(fileURLWithPath: "/tmp/lt-openrouter-magnet-save")
        let (router, _, errors) = await makeRouter(engine: engine, savePath: savePath)
        let link = "magnet:?xt=urn:btih:F6A86EEE64D65F3F970F22F64E584DFBF3A76D84"

        await router.process([URL(string: link)!])

        XCTAssertEqual(engine.addedLinks, [link],
                       "the magnet item must land in the session through the "
                       + "EXISTING add path (the engine's recorded addMagnet)")
        XCTAssertEqual(engine.addedSavePaths, [savePath],
                       "the GUI add rule's resolved folder must reach the add "
                       + "as the explicit per-add override")
        XCTAssertTrue(errors.errors.isEmpty, "a successful add surfaces no error: \(errors.errors)")
    }

    func testTorrentFileItemLandsInTheSessionWithItsBytes() async throws {
        let engine = FakeEngine()
        let bytes = Data("open-path-torrent-bytes".utf8)
        let file = tempDir.appendingPathComponent("opened.torrent")
        try bytes.write(to: file)
        let (router, _, errors) = await makeRouter(engine: engine)

        await router.process([file])

        XCTAssertEqual(engine.addedData, [bytes],
                       "the file's contents must reach the engine through the "
                       + "existing add path")
        XCTAssertTrue(errors.errors.isEmpty, "a successful add surfaces no error: \(errors.errors)")
    }

    func testIgnoredItemsAddNothingAndSurfaceNothing() async {
        let engine = FakeEngine()
        let (router, _, errors) = await makeRouter(engine: engine)

        await router.process([
            URL(string: "https://example.org/page")!,
            tempDir.appendingPathComponent("notes.txt"),
        ])

        XCTAssertTrue(engine.addedData.isEmpty && engine.addedLinks.isEmpty,
                      "ignored items must add NOTHING to the session")
        XCTAssertTrue(errors.errors.isEmpty,
                      "ignored items are silent by design (5c's drop discipline)")
    }

    func testMultipleItemsAllProcess() async throws {
        let engine = FakeEngine()
        let magnetLink = "magnet:?xt=urn:btih:44F71FBAAB6C1D4293944613B83E93DA21E7A92E"
        let fileBytes = Data("second-item-bytes".utf8)
        let file = tempDir.appendingPathComponent("second.torrent")
        try fileBytes.write(to: file)
        let (router, model, errors) = await makeRouter(engine: engine)

        await router.process([URL(string: magnetLink)!, file])

        XCTAssertEqual(engine.addedLinks, [magnetLink], "the magnet item processed")
        XCTAssertEqual(engine.addedData, [fileBytes], "the file item processed")
        let rowCount = await MainActor.run { model.rows.count }
        XCTAssertEqual(rowCount, 2, "both items landed as rows in the one session")
        XCTAssertTrue(errors.errors.isEmpty)
    }

    func testEngineRejectedAddSurfacesAndCreatesNoRow() async {
        let engine = FakeEngine()
        engine.setAddError(FakeEngineError.addRejected)
        let (router, model, errors) = await makeRouter(engine: engine)

        await router.process([URL(string: "magnet:?xt=urn:btih:abc")!])

        XCTAssertEqual(errors.errors.count, 1,
                       "an engine-rejected add must surface exactly one error "
                       + "through the presenter: \(errors)")
        XCTAssertTrue(errors.errors.first?.contains("could not add the magnet link") == true,
                      "the surfaced message must name the failed kind: \(errors)")
        let rowCount = await MainActor.run { model.rows.count }
        XCTAssertEqual(rowCount, 0,
                       "the view model's contract: a failed add creates NO row")
    }

    func testUnreadableTorrentFileSurfacesAndDoesNotStopTheBatch() async throws {
        let engine = FakeEngine()
        let missing = tempDir.appendingPathComponent("gone.torrent")
        let goodBytes = Data("good-bytes".utf8)
        let good = tempDir.appendingPathComponent("good.torrent")
        try goodBytes.write(to: good)
        let (router, _, errors) = await makeRouter(engine: engine)

        await router.process([missing, good])

        XCTAssertEqual(errors.errors.count, 1,
                       "the unreadable file must surface exactly one error: \(errors)")
        XCTAssertTrue(errors.errors.first?.contains("could not read the file") == true,
                      "the message must name the read failure: \(errors)")
        XCTAssertEqual(engine.addedData, [goodBytes],
                       "the batch must CONTINUE past the unreadable file")
    }

    func testCancelledSaveFolderSkipsTheItemSilently() async {
        let engine = FakeEngine()
        let box = ErrorBox()
        let model = await TorrentListViewModel(engine: engine, savePath: URL(fileURLWithPath: "/tmp"))
        let router = await TorrentOpenRouter(
            viewModelProvider: { model },
            saveFolderResolver: { nil }, // the user cancelled the chooser
            errorPresenter: { box.record($0) })

        await router.process([URL(string: "magnet:?xt=urn:btih:abc")!])

        XCTAssertTrue(engine.addedLinks.isEmpty,
                      "a cancelled save-folder choice SKIPS the add")
        XCTAssertTrue(box.errors.isEmpty,
                      "cancellation is the user changing their mind — silent")
    }

    func testFailedBootstrapSurfacesOneErrorAndAddsNothing() async {
        let box = ErrorBox()
        let engine = FakeEngine()
        let router = await TorrentOpenRouter(
            viewModelProvider: { nil }, // bootstrap failed / published nothing
            saveFolderResolver: { URL(fileURLWithPath: "/tmp") },
            errorPresenter: { box.record($0) })

        await router.process([
            URL(string: "magnet:?xt=urn:btih:abc")!,
            tempDir.appendingPathComponent("x.torrent"),
        ])

        XCTAssertEqual(box.errors.count, 1,
                       "a failed bootstrap surfaces ONE error for the batch: "
                       + "\(box.errors)")
        XCTAssertTrue(box.errors.first?.contains("could not start its torrent session") == true)
        XCTAssertTrue(engine.addedLinks.isEmpty && engine.addedData.isEmpty,
                      "nothing is added when the session never started")
    }

    // MARK: The host bundle's declarations (project.yml -> built plist)

    func testHostAppBundleDeclaresMagnetSchemeAndTorrentDocumentType() throws {
        // The hosted run's Bundle.main IS the app bundle — the Info.plist
        // xcodegen generated from project.yml. These assertions are the
        // rename-proof pin for the two string constants the router and
        // the registration key on: a project.yml rename without a code
        // rename fails HERE, not in the user's default-handler state.
        let info = try XCTUnwrap(
            Bundle.main.infoDictionary, "the host app bundle has no Info.plist")

        // magnet: URL scheme — CFBundleURLTypes carries the scheme the
        // router classifies on.
        let urlTypes = try XCTUnwrap(
            info["CFBundleURLTypes"] as? [[String: Any]],
            "CFBundleURLTypes missing from the built Info.plist")
        let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        XCTAssertTrue(schemes.contains(TorrentOpenRouter.magnetScheme),
                      "the built bundle must declare the scheme "
                      + "\(TorrentOpenRouter.magnetScheme); declared: \(schemes)")

        // The app's exported .torrent UTI — declared AND referenced by the
        // document type, with the torrent extension tag.
        let exported = try XCTUnwrap(
            info["UTExportedTypeDeclarations"] as? [[String: Any]],
            "UTExportedTypeDeclarations missing from the built Info.plist")
        let exportedIdentifiers = exported.compactMap { $0["UTTypeIdentifier"] as? String }
        XCTAssertTrue(exportedIdentifiers.contains(
            DefaultHandlerRegistration.torrentContentTypeIdentifier),
            "the built bundle must export \(DefaultHandlerRegistration.torrentContentTypeIdentifier); "
            + "exported: \(exportedIdentifiers)")
        let torrentExport = try XCTUnwrap(
            exported.first { $0["UTTypeIdentifier"] as? String
                == DefaultHandlerRegistration.torrentContentTypeIdentifier })
        let tagSpec = try XCTUnwrap(
            torrentExport["UTTypeTagSpecification"] as? [String: Any])
        let extensions = try XCTUnwrap(
            tagSpec["public.filename-extension"] as? [String])
        XCTAssertTrue(extensions.contains("torrent"),
                      "the exported type must tag the torrent extension; tagged: \(extensions)")

        // The document type references the exported identifier.
        let docTypes = try XCTUnwrap(
            info["CFBundleDocumentTypes"] as? [[String: Any]],
            "CFBundleDocumentTypes missing from the built Info.plist")
        let contentTypes = docTypes.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
        XCTAssertTrue(contentTypes.contains(
            DefaultHandlerRegistration.torrentContentTypeIdentifier),
            "the document type must list the exported identifier; listed: \(contentTypes)")
    }
}