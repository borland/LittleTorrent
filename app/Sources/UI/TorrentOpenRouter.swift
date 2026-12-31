// LittleTorrent — app layer: the LaunchServices open-item router — the
// app side of "handles magnet links and .torrent files". UI code here
// must never name a bridge type.
//
// Routing: every accepted item lands through the EXISTING add path
// (`TorrentListViewModel.add`/`addMagnet`), so rows, library persistence,
// and restart restore apply unchanged. Opening an item from Finder is an
// interactive GUI event, so the save folder comes from `GuiSaveFolderRule`
// (a cancelled chooser skips that item silently).
//
// Cold launch vs already running: `application(_:open:)` can arrive
// before any window exists, so the router awaits the process-wide
// bootstrap itself (idempotent) — no URL is ever dropped because "the
// app wasn't ready yet".
//
// Edge cases: multiple URLs process in order; a non-magnet, non-.torrent
// URL is ignored silently; an unreadable file or rejected add is surfaced
// via the error presenter and the remaining URLs still process; bootstrap
// failure is surfaced once, never a crash.

import AppKit
import Foundation

// MARK: - Classification

/// What an opened URL means to LittleTorrent.
enum OpenedItemKind: Equatable {
    /// A `magnet:` URL; the absolute-string form is the add input.
    case magnet(link: String)
    /// A file URL with a `.torrent` extension. The plain extension compare
    /// is used because `UTType(filenameExtension:)` returns an optional
    /// and its nil path is deliberately not owned here.
    case torrentFile(URL)
    case ignored
}

// MARK: - Router

/// Routes LaunchServices-opened URLs into the torrent list. Every
/// external effect is injected; the production defaults are the only
/// place the real world is touched. Tests inject recorders — no test can
/// present a real panel or alert.
@MainActor
final class TorrentOpenRouter {

    nonisolated static let magnetScheme = "magnet"

    /// Tests construct their own instance over the injected seams; the
    /// shared one is never touched by a test.
    static let shared = TorrentOpenRouter()

    private let viewModelProvider: @MainActor () async -> TorrentListViewModel?

    /// nil = cancelled.
    private let saveFolderResolver: @MainActor () async -> URL?

    private let errorPresenter: @MainActor (String) -> Void

    init(
        viewModelProvider: @escaping @MainActor () async -> TorrentListViewModel? = {
            // The cold-launch case: this is the first bootstrap trigger
            // when no window has run its `.task` yet. Idempotent.
            await AppSessionHolder.shared.startBootstrapIfNeeded()
            return AppSessionHolder.shared.viewModel
        },
        saveFolderResolver: @escaping @MainActor () async -> URL? = {
            await GuiSaveFolderRule.resolve()
        },
        errorPresenter: @escaping @MainActor (String) -> Void = { message in
            let alert = NSAlert()
            alert.messageText = "LittleTorrent"
            alert.informativeText = message
            alert.runModal()
        }
    ) {
        self.viewModelProvider = viewModelProvider
        self.saveFolderResolver = saveFolderResolver
        self.errorPresenter = errorPresenter
    }

    /// `URL.scheme` PRESERVES the case as written, so the explicit
    /// `lowercased()` is what makes the compare case-insensitive — do not
    /// remove it (URL schemes are case-insensitive per RFC 3986).
    nonisolated static func kind(for url: URL) -> OpenedItemKind {
        if url.scheme?.lowercased() == magnetScheme {
            return .magnet(link: url.absoluteString)
        }
        if url.isFileURL,
           url.pathExtension.caseInsensitiveCompare("torrent") == .orderedSame {
            return .torrentFile(url)
        }
        return .ignored
    }

    /// Fire-and-forget: the app delegate must return promptly; the
    /// processing can take as long as the session start.
    func handle(urls: [URL]) {
        Task {
            await process(urls)
        }
    }

    /// Internal seam — unit tests await this directly.
    func process(_ urls: [URL]) async {
        guard let viewModel = await viewModelProvider() else {
            // ONE surfaced failure for the batch; no items added.
            errorPresenter(
                "LittleTorrent could not start its torrent session — "
                + "the opened item(s) were not added.")
            return
        }
        for url in urls {
            switch Self.kind(for: url) {
            case .ignored:
                continue
            case .magnet(let link):
                guard let savePath = await saveFolderResolver() else { continue }
                do {
                    _ = try await viewModel.addMagnet(link: link, savePath: savePath)
                } catch {
                    errorPresenter(
                        "LittleTorrent could not add the magnet link "
                        + "\(url.absoluteString): \(error)")
                }
            case .torrentFile(let fileURL):
                guard let data = try? Data(contentsOf: fileURL) else {
                    errorPresenter(
                        "LittleTorrent could not read the file "
                        + "\(fileURL.path).")
                    continue
                }
                guard let savePath = await saveFolderResolver() else { continue }
                do {
                    _ = try await viewModel.add(torrentData: data, savePath: savePath)
                } catch {
                    errorPresenter(
                        "LittleTorrent could not add the file "
                        + "\(fileURL.lastPathComponent): \(error)")
                }
            }
        }
    }
}