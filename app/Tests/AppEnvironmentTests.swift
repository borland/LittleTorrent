import XCTest
@testable import LittleTorrent

// Unit form of the `appenv` selftest scenario, migrated in the 2026-12-26
// selftest trim (improvements.md: "move anything that can be done in fast
// XCtests over there"). The composition root's directory resolution and its
// settings-construction path are pure app-layer logic — driven here against
// FakeEngine (no libtorrent, no bridge, no window).
//
// What did NOT move: the real-engine lifecycle leg of `appenv` check 3
// (stop() persisting session-state.dat INTO the temp resume dir) — that
// needs the real LibTorrentEngine and stays proven by the `resume`
// scenario's `session-state-written` check (the state file the
// implementation wrote, content-asserted) and the `session` scenario's
// start+stop lifecycle.
//
// Test-path discipline (F12): the resume-directory resolution is asserted
// with createIfAbsent: false — resolving the URL has no filesystem side
// effect, so the hosted suite never creates or touches the user's real
// Application Support directory.

final class AppEnvironmentTests: XCTestCase {

    // MARK: Directory resolution (appenv checks 1 + 2)

    func testResolveDownloadsDirectoryHasDownloadsComponent() {
        // appenv check 1: resolution returns a non-nil URL whose
        // lastPathComponent is "Downloads". Resolving the URL does not
        // touch the folder's contents, so this is prompt-free and
        // side-effect-free.
        let downloads = AppEnvironment.resolveDownloadsDirectory()
        XCTAssertNotNil(downloads,
                        "FileManager must resolve a downloadsDirectory URL")
        XCTAssertEqual(downloads?.lastPathComponent, "Downloads",
                       "the resolved downloads directory must be the user's "
                       + "Downloads folder (path: \(downloads?.path ?? "<nil>"))")
    }

    func testResolveResumeDirectoryIsApplicationSupportLittleTorrent() throws {
        // appenv check 2: the resolved resume directory lives under
        // Application Support and ends in "LittleTorrent" — resolved with
        // createIfAbsent: false, so the suite never creates or uses the
        // real directory (F12 discipline).
        let resume = try AppEnvironment.resolveResumeDirectory(createIfAbsent: false)
        XCTAssertEqual(resume.lastPathComponent, "LittleTorrent",
                       "the resume directory must be named LittleTorrent "
                       + "(path: \(resume.path))")
        XCTAssertTrue(resume.path.contains("/Application Support/"),
                      "the resume directory must live under Application "
                      + "Support (path: \(resume.path))")
    }

    // MARK: Settings construction (appenv check 3, unit leg)

    func testStartSessionFlowsEnvironmentDirectoriesIntoEngineSettings() async throws {
        // appenv check 3's settings-construction leg: startSession builds
        // settings via makeSettings(savePath:) — the environment's injected
        // resume directory AND the given save path must reach the engine's
        // start(settings:) untouched. A construction that ignored the
        // directories (or swapped them) cannot pass: both values are
        // asserted distinctly.
        let resumeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-appenv-resume-\(UUID().uuidString)",
                                   isDirectory: true)
        let saveDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-appenv-save-\(UUID().uuidString)",
                                   isDirectory: true)
        let engine = FakeEngine()
        let env = try AppEnvironment(resumeDirectory: resumeDir, engine: engine)
        try await env.startSession(savePath: saveDir)

        let settings = try XCTUnwrap(engine.lastStartSettings,
                                     "startSession must have started the engine")
        XCTAssertEqual(settings.resumeDirectory, resumeDir,
                       "the environment's resume directory must flow into "
                       + "the session settings")
        XCTAssertEqual(settings.savePath, saveDir,
                       "the save path passed to startSession must flow into "
                       + "the session settings")
        XCTAssertEqual(engine.startCount, 1)
    }

    func testStopSessionStopsTheEngine() async throws {
        // appenv check 3's lifecycle leg (unit form): stopSession routes to
        // the engine's stop(). The REAL persistence proof (session-state.dat
        // landing in the resume dir with size > 0 after stop) is the
        // `resume` scenario's session-state-written check — libtorrent's
        // write is not FakeEngine-expressible.
        let resumeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-appenv-stop-\(UUID().uuidString)",
                                   isDirectory: true)
        let engine = FakeEngine()
        let env = try AppEnvironment(resumeDirectory: resumeDir, engine: engine)
        try await env.startSession(savePath: resumeDir)
        await env.stopSession()
        XCTAssertEqual(engine.stopCount, 1,
                       "stopSession must route to the engine's stop()")
    }
}