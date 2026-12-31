// LittleTorrent — app layer: composition root.
// UI code here must never name a bridge type (only EngineLibtorrent/
// touches the bridge). The engine is exposed as `any TorrentEngine`;
// everything downstream depends on that protocol, not the concrete type.

import Foundation

/// App-environment composition failures.
enum AppEnvironmentError: Error {
    /// FileManager could not resolve an Application Support directory.
    case applicationSupportUnavailable
}

struct AppEnvironment {
    let downloadDirectory: URL?
    /// Where session state persists. Created if absent when default;
    /// an injected directory (selftests) is used as given.
    let resumeDirectory: URL
    let engine: any TorrentEngine

    init(resumeDirectory: URL? = nil, engine: (any TorrentEngine)? = nil) throws {
        downloadDirectory = AppEnvironment.resolveDownloadsDirectory()
        if let resumeDirectory {
            self.resumeDirectory = resumeDirectory
        } else {
            self.resumeDirectory = try AppEnvironment.resolveResumeDirectory()
        }
        self.engine = engine ?? LibTorrentEngine()
    }

    /// The Downloads directory, or nil if unresolvable. Prompt-free:
    /// resolving the URL does not touch the folder's contents.
    static func resolveDownloadsDirectory() -> URL? {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    }

    /// `Application Support/LittleTorrent`. `createIfAbsent: false`
    /// resolves the path without creating it (no filesystem side effect).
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

    /// Queue limits are required (no default) so the app's defaults live
    /// in exactly one place, `AppPreferences.queueLimits`.
    func makeSettings(savePath: URL, queueLimits: QueueLimits) -> SessionSettings {
        SessionSettings(
            savePath: savePath,
            resumeDirectory: resumeDirectory,
            maxActiveDownloads: queueLimits.maxActiveDownloads,
            maxActiveSeeds: queueLimits.maxActiveSeeds)
    }

    func startSession(savePath: URL, queueLimits: QueueLimits) async throws {
        try await engine.start(settings: makeSettings(savePath: savePath,
                                                      queueLimits: queueLimits))
    }

    func stopSession() async {
        await engine.stop()
    }
}