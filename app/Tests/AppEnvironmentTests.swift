import XCTest
@testable import LittleTorrent

// Directory resolution is asserted with createIfAbsent: false, so the
// hosted suite never touches the user's real Application Support directory.

final class AppEnvironmentTests: XCTestCase {

    // MARK: directory resolution

    func testResolveDownloadsDirectoryHasDownloadsComponent() {
        // Resolving the URL doesn't touch the folder's contents, so this is
        // prompt-free and side-effect-free.
        let downloads = AppEnvironment.resolveDownloadsDirectory()
        XCTAssertNotNil(downloads,
                        "FileManager must resolve a downloadsDirectory URL")
        XCTAssertEqual(downloads?.lastPathComponent, "Downloads",
                       "the resolved downloads directory must be the user's "
                       + "Downloads folder (path: \(downloads?.path ?? "<nil>"))")
    }

    func testResolveResumeDirectoryIsApplicationSupportLittleTorrent() throws {
        let resume = try AppEnvironment.resolveResumeDirectory(createIfAbsent: false)
        XCTAssertEqual(resume.lastPathComponent, "LittleTorrent",
                       "the resume directory must be named LittleTorrent "
                       + "(path: \(resume.path))")
        XCTAssertTrue(resume.path.contains("/Application Support/"),
                      "the resume directory must live under Application "
                      + "Support (path: \(resume.path))")
    }

    // MARK: settings construction

    func testStartSessionFlowsEnvironmentDirectoriesIntoEngineSettings() async throws {
        // Both directories asserted distinctly, so a construction that
        // swapped or dropped them can't pass.
        let resumeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-appenv-resume-\(UUID().uuidString)",
                                   isDirectory: true)
        let saveDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-appenv-save-\(UUID().uuidString)",
                                   isDirectory: true)
        let engine = FakeEngine()
        let env = try AppEnvironment(resumeDirectory: resumeDir, engine: engine)
        try await env.startSession(savePath: saveDir,
                                   queueLimits: AppPreferences().queueLimits)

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

    func testStartSessionFlowsQueueLimitsIntoEngineSettings() async throws {
        // Distinctive values so a construction that dropped, swapped, or
        // defaulted them can't pass.
        let resumeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-appenv-qlimits-\(UUID().uuidString)",
                                   isDirectory: true)
        let saveDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-appenv-qlimits-save-\(UUID().uuidString)",
                                   isDirectory: true)
        let engine = FakeEngine()
        let env = try AppEnvironment(resumeDirectory: resumeDir, engine: engine)
        try await env.startSession(savePath: saveDir,
                                   queueLimits: QueueLimits(maxActiveDownloads: 7,
                                                            maxActiveSeeds: 2))

        let settings = try XCTUnwrap(engine.lastStartSettings,
                                     "startSession must have started the engine")
        XCTAssertEqual(settings.maxActiveDownloads, 7,
                       "maxActiveDownloads must flow from the queueLimits argument")
        XCTAssertEqual(settings.maxActiveSeeds, 2,
                       "maxActiveSeeds must flow from the queueLimits argument")
    }

    func testStartSessionFlowsUnlimitedSeedsAsNil() async throws {
        // The app layer must never substitute a number for "unlimited"; the
        // nil→-1 sentinel mapping belongs to EngineLibtorrent.
        let resumeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-appenv-qunl-\(UUID().uuidString)",
                                   isDirectory: true)
        let saveDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-appenv-qunl-save-\(UUID().uuidString)",
                                   isDirectory: true)
        let engine = FakeEngine()
        let env = try AppEnvironment(resumeDirectory: resumeDir, engine: engine)
        try await env.startSession(savePath: saveDir,
                                   queueLimits: AppPreferences().queueLimits)

        let settings = try XCTUnwrap(engine.lastStartSettings,
                                     "startSession must have started the engine")
        XCTAssertEqual(settings.maxActiveDownloads, 3,
                       "the documented default downloads limit is 3")
        XCTAssertNil(settings.maxActiveSeeds,
                     "the documented default seeds limit is unlimited (nil), "
                     + "never a number")
    }

    func testStopSessionStopsTheEngine() async throws {
        let resumeDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lt-xctest-appenv-stop-\(UUID().uuidString)",
                                   isDirectory: true)
        let engine = FakeEngine()
        let env = try AppEnvironment(resumeDirectory: resumeDir, engine: engine)
        try await env.startSession(savePath: resumeDir,
                                   queueLimits: AppPreferences().queueLimits)
        await env.stopSession()
        XCTAssertEqual(engine.stopCount, 1,
                       "stopSession must route to the engine's stop()")
    }
}