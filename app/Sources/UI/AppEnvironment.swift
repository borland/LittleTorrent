// LittleTorrent — app layer: composition root (piece 3a).
//
// Boundary discipline (2a-Q1(a)): everything in app/Sources/UI/ is UI/app
// code and must never name a bridge type — only EngineLibtorrent/ touches
// the bridge. Naming LibTorrentEngine (the sanctioned Swift engine) from
// here is intended, but the engine is exposed as `any TorrentEngine`:
// everything downstream (view model, views, selftests) depends on that
// protocol, never on the concrete type.

import Foundation

/// App-environment composition failures.
enum AppEnvironmentError: Error {
    /// FileManager could not resolve an Application Support directory.
    case applicationSupportUnavailable
}

/// Composition root: resolves the directories the app uses, constructs the
/// engine, and builds session settings.
///
/// - `downloadDirectory` is nil-safe: resolution failure leaves it `nil`
///   (reported by callers, never a crash).
/// - `resumeDirectory` defaults to `Application Support/LittleTorrent` and
///   is created there if absent. Tests inject a temp directory instead, so
///   the headless suite never touches the real one.
/// - `engine` is the injection point: downstream code consumes it as
///   `any TorrentEngine`.
struct AppEnvironment {
    /// The user's Downloads directory, or `nil` if unresolvable.
    let downloadDirectory: URL?
    /// Directory session state persists into. Exists after init when it is
    /// the default Application Support location (created if absent); an
    /// injected directory is used as given.
    let resumeDirectory: URL
    /// The engine instance — consumed downstream as `any TorrentEngine`.
    let engine: any TorrentEngine

    /// - Parameters:
    ///   - resumeDirectory: override for where session state persists
    ///     (selftests inject temp dirs). `nil` resolves the app's real
    ///     Application Support location and creates it if absent.
    ///   - engine: injection point for tests (AppSessionHolderTests drives
    ///     the composition root against FakeEngine). `nil` — the production
    ///     path — constructs the sanctioned Swift engine.
    init(resumeDirectory: URL? = nil, engine: (any TorrentEngine)? = nil) throws {
        downloadDirectory = AppEnvironment.resolveDownloadsDirectory()
        if let resumeDirectory {
            self.resumeDirectory = resumeDirectory
        } else {
            self.resumeDirectory = try AppEnvironment.resolveResumeDirectory()
        }
        self.engine = engine ?? LibTorrentEngine()
    }

    /// The user's Downloads directory, or `nil` if unresolvable (reported,
    /// never a crash). Resolving the URL does not touch the folder's
    /// contents, so this is prompt-free.
    static func resolveDownloadsDirectory() -> URL? {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    }

    /// `Application Support/LittleTorrent`.
    /// - Parameter createIfAbsent: creates the directory when `true` (the
    ///   default — the GUI composition root's job). Selftests pass `false`
    ///   to assert the resolved path without any filesystem side effect.
    static func resolveResumeDirectory(createIfAbsent: Bool = true) throws -> URL {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw AppEnvironmentError.applicationSupportUnavailable
        }
        let dir = appSupport.appendingPathComponent("LittleTorrent", isDirectory: true)
        if createIfAbsent {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// Session settings for this environment: the given save path, this
    /// environment's resume directory, and the queue limits.
    ///
    /// The queue limits are REQUIRED (no defaulted parameter — the app's
    /// documented defaults live in exactly ONE place, the
    /// `AppPreferences.queueLimits` field default, and every caller passes
    /// the loaded/persisted value explicitly; a defaulted parameter here
    /// would invite a second, divergent default). The engine maps each
    /// `nil` limit to libtorrent's unlimited sentinel at session
    /// construction (LibTorrentEngine.start — see SessionSettings' field
    /// docs).
    func makeSettings(savePath: URL, queueLimits: QueueLimits) -> SessionSettings {
        SessionSettings(
            savePath: savePath,
            resumeDirectory: resumeDirectory,
            maxActiveDownloads: queueLimits.maxActiveDownloads,
            maxActiveSeeds: queueLimits.maxActiveSeeds)
    }

    /// Starts the session with settings built by
    /// `makeSettings(savePath:queueLimits:)`.
    func startSession(savePath: URL, queueLimits: QueueLimits) async throws {
        try await engine.start(settings: makeSettings(savePath: savePath,
                                                      queueLimits: queueLimits))
    }

    /// Stops the session.
    func stopSession() async {
        await engine.stop()
    }
}