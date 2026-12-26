// LittleTorrent — app layer: the LaunchServices open-item router
// (default-handler requirement, 2026-12-26).
//
// Boundary discipline (2a-Q1(a)): this lives in app/Sources/UI/ and must
// never name a bridge type — only EngineLibtorrent/ touches the bridge.
// It names only the app-session holder, the view model, the GUI save-
// folder rule, and platform APIs.
//
// WHAT THIS IS: the app side of "the app handles magnet links and
// .torrent files". The Info.plist declarations (project.yml:
// CFBundleURLTypes for magnet:, CFBundleDocumentTypes + the exported
// com.littorrent.torrent type for .torrent) make the app a
// LaunchServices candidate; when the system hands the app an item —
// Finder double-click, a browser magnet: click, `open -a LittleTorrent
// <file|url>`, cold launch or already running — NSApplication routes it
// to the app delegate's `application(_:open:)` (ScriptingRegistration
// .swift), which forwards every URL here.
//
// ROUTING (one path, the EXISTING app-layer add path — no parallel add):
// every accepted item lands in the torrent list through
// `TorrentListViewModel.add`/`addMagnet` — the same methods the toolbar,
// drag-and-drop, and the AE surface use — so rows, library persistence
// (library.json mirroring), and quit/restart restore all apply unchanged.
// The save folder comes from the GUI add rule (`GuiSaveFolderRule`):
// opening an item from Finder IS an interactive GUI event, so ask-
// each-time presents the folder chooser exactly like a dropped file
// does (a cancelled chooser skips that item silently — the user changed
// their mind). The AE/scripting paths keep their no-panel rule; this is
// NOT one of them.
//
// COLD LAUNCH vs ALREADY RUNNING: `application(_:open:)` fires in both
// states, and on a cold launch it can arrive before any window exists
// (nothing has called `startBootstrapIfNeeded` yet). The router therefore
// AWAITS the process-wide bootstrap itself
// (`AppSessionHolder.shared.startBootstrapIfNeeded()` — idempotent by
// construction, improvement 1): the first opener boots the session, and
// a window opening later joins the same task. No URL is ever dropped
// because "the app wasn't ready yet".
//
// EDGE CASES (documented behavior, unit-pinned in TorrentOpenRouterTests):
//  - multiple URLs: processed in order, one after another;
//  - a non-magnet, non-`.torrent` URL: ignored silently (same discipline
//    as 5c's drop handler — never a crash, never an error for something
//    the app was never asked to handle);
//  - an unreadable `.torrent` file, or an add the engine rejects: the
//    failure is SURFACED (the error presenter — an NSAlert in
//    production) and the remaining URLs still process; a failed add
//    creates no row and persists nothing (the view model's contract);
//  - bootstrap failure: surfaced once through the error presenter, no
//    items added, never a crash.

import AppKit
import Foundation

// MARK: - Classification

/// What an opened URL means to LittleTorrent. Pure value — the
/// classification half of the router is a total function over URLs
/// (XCTest-able without any session).
enum OpenedItemKind: Equatable {
    /// A `magnet:` URL — the absolute-string form is the add input
    /// (the engine parses the link; the row exists immediately, its name
    /// arriving with the metadata).
    case magnet(link: String)
    /// A file URL whose extension is `.torrent` (case-insensitive — the
    /// 3e/5c extension-comparison discipline: `UTType(filenameExtension:)`
    /// returns an OPTIONAL and its nil path is deliberately not owned
    /// here; the plain extension compare is total and deterministic).
    case torrentFile(URL)
    /// Anything else — ignored silently.
    case ignored
}

// MARK: - Router

/// Routes LaunchServices-opened URLs into the torrent list.
///
/// `@MainActor` throughout (the view model is main-actor; the panel rule
/// is main-actor). The delegate entry point (`handle(urls:)`) hops onto
/// the main actor itself; the processing (`process(_:)`) is internal so
/// the unit tests await it directly.
///
/// Testability seams (D6 discipline — every external effect is injected;
/// the production defaults are the only place the real world is touched):
///  - `viewModelProvider` — the bootstrapped view model, or nil. Default:
///    await the process-wide bootstrap, then read its published model.
///  - `saveFolderResolver` — the GUI add rule. Default: `GuiSaveFolderRule.resolve()`.
///  - `errorPresenter` — how a failure reaches the user. Default: an
///    application-modal NSAlert. Tests inject a recorder — no test can
///    ever present a real panel or alert.
@MainActor
final class TorrentOpenRouter {

    /// The URL scheme the app declares for magnet links (project.yml's
    /// CFBundleURLTypes — unit-pinned against the built bundle's plist by
    /// testHostAppBundleDeclaresMagnetSchemeAndTorrentDocumentType).
    /// `nonisolated`: a Sendable constant the nonisolated `kind(for:)`
    /// (and the synchronous unit tests) read — no actor state involved.
    nonisolated static let magnetScheme = "magnet"

    /// The process-wide instance the app delegate forwards to (the F7
    /// static-holder precedent — created on first use, retained for the
    /// process lifetime). Tests construct their OWN instance over the
    /// injected seams; the shared one is never touched by a test.
    static let shared = TorrentOpenRouter()

    /// The bootstrapped view model to add through, or nil when the
    /// session could not start.
    private let viewModelProvider: @MainActor () async -> TorrentListViewModel?

    /// The GUI add rule's save-folder resolution (nil = cancelled).
    private let saveFolderResolver: @MainActor () async -> URL?

    /// How a failure is surfaced to the user. Main-actor typed: the
    /// router only ever calls it from `process` (main-actor), and the
    /// production presenter is an NSAlert — a main-actor API. (A
    /// nonisolated recorder closure — the tests' — converts to this
    /// form freely; its own lock-guarded box keeps it total.)
    private let errorPresenter: @MainActor (String) -> Void

    init(
        viewModelProvider: @escaping @MainActor () async -> TorrentListViewModel? = {
            // The cold-launch case: this is the FIRST bootstrap trigger
            // when the app was launched to open an item and no window has
            // run its `.task` yet. Idempotent — a window opening later
            // joins the same task (AppSessionHolder, improvement 1).
            await AppSessionHolder.shared.startBootstrapIfNeeded()
            return AppSessionHolder.shared.viewModel
        },
        saveFolderResolver: @escaping @MainActor () async -> URL? = {
            await GuiSaveFolderRule.resolve()
        },
        errorPresenter: @escaping @MainActor (String) -> Void = { message in
            // The production surfacing: an app-modal alert naming the
            // failed item. The router is main-actor when it calls this,
            // so runModal is on the main thread by construction.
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

    /// Classifies one opened URL. Total and pure (the file header's
    /// edge-case table): scheme compare is case-insensitive (URL schemes
    /// are case-insensitive per RFC 3986 — and `URL.scheme` PRESERVES the
    /// case as written, verified on this host 2026-12-26:
    /// `URL(string: "MAGNET:...")!.scheme == "MAGNET"`, so the explicit
    /// `lowercased()` IS what makes the compare case-insensitive — do not
    /// remove it), the extension compare is case-insensitive (5c's
    /// drop-handler discipline).
    ///
    /// `nonisolated`: the classification touches no actor state — the
    /// unit tests call it from synchronous test bodies.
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

    /// The delegate entry point: fire-and-forget — the app delegate must
    /// return promptly; the processing awaits the bootstrap and can take
    /// as long as the session start. Main-actor (the caller on the app
    /// delegate's nonisolated side hops via `Task { @MainActor in ... }`,
    /// the same pattern the delegate's quit path uses).
    func handle(urls: [URL]) {
        Task {
            await process(urls)
        }
    }

    /// Processes the opened URLs in order (internal seam — the unit
    /// tests await this directly instead of polling).
    func process(_ urls: [URL]) async {
        guard let viewModel = await viewModelProvider() else {
            // Bootstrap failed (or published nothing): ONE surfaced
            // failure for the batch, never a crash, no items added.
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