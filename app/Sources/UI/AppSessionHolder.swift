// LittleTorrent — app layer: the process-wide app session.
//
// WHY THIS FILE EXISTS: the composition root used to live in the window's
// `@State`, which is window-scoped — closing the main window destroyed the
// session, and a dock-icon reopen bootstrapped a FRESH engine and showed
// a blank window. The bootstrapped state (engine + view model) lives here
// in a process-wide singleton; the window view is a thin observer. Closing
// the window tears down only the view, so downloads keep running and
// reopening re-observes the same state.

import Foundation

/// Process-wide owner of the bootstrapped session state: the view model
/// (and through it the engine session), plus the bootstrap outcome.
@MainActor
final class AppSessionHolder: ObservableObject {

    /// Created on first use, retained for the process lifetime.
    static let shared = AppSessionHolder()

    /// Non-nil once bootstrap has succeeded; published so every open
    /// window re-renders when bootstrap completes.
    @Published private(set) var viewModel: TorrentListViewModel?

    /// Non-nil when bootstrapping failed; shown instead of the list.
    @Published private(set) var startupError: String?

    /// Deliberately NOT persisted: a relaunch that restored the window
    /// shows the honest "No torrent selected" state instead of guessing.
    @Published private(set) var propertiesTargetID: TorrentID?

    /// The list view calls this right before `openWindow(id:)` — target
    /// first, then open (the window reads the published target when it
    /// (re)renders).
    func setPropertiesTarget(_ id: TorrentID) {
        propertiesTargetID = id
    }

    /// nil when the session is not up or the id is unknown; the properties
    /// model treats both as `.absent` and keeps polling (self-healing).
    func torrent(id: TorrentID) async -> (any Torrent)? {
        guard let environment else { return nil }
        return await environment.engine.torrent(id: id)
    }

    /// Applied to the LIVE session, no restart (libtorrent re-runs its
    /// queue manager on the settings change). No-op when the session is
    /// not up: the change is already persisted, so the next launch's
    /// construction applies it.
    func applyQueueLimits(_ limits: QueueLimits) async {
        guard let environment else { return }
        await environment.engine.setQueueLimits(limits)
    }

    /// Injected for tests (a FakeEngine over a temp resume directory).
    private let environmentFactory: @MainActor () throws -> AppEnvironment

    /// Injected for tests (a recording closure).
    private let scriptingInstaller: @MainActor (TorrentListViewModel) -> Void

    /// nil when bootstrap has not been started, or failed and may be
    /// retried by a new caller.
    private var bootstrapTask: Task<Void, Never>?

    /// Retained for the process lifetime — the quit path's
    /// `persistForTermination` needs the engine after bootstrap completes.
    private var environment: AppEnvironment?

    /// nil on the test path or when unwired. Retained for the process
    /// lifetime so the assertion survives the window closing; released on
    /// the quit path by `persistForTermination`.
    private var sleepController: SleepPreventionController?

    /// nil on the test path (a hosted XCTest run launches the real app,
    /// so a test-driven torrent must never mutate the real dock icon) or
    /// on failed bootstrap. Retained for the process lifetime so the badge
    /// survives the window closing.
    private var dockBadgeController: DockBadgeController?

    init(
        environmentFactory: @escaping @MainActor () throws -> AppEnvironment = {
            try AppEnvironment()
        },
        scriptingInstaller: @escaping @MainActor (TorrentListViewModel) -> Void = { model in
            // The forwarder registered at app launch routes events here
            // from now on; before this line it answers "still starting up".
            ScriptingAEForwarder.shared.installHandler(
                ScriptingEventHandler(commands: ScriptingCommands(viewModel: model)))
        }
    ) {
        self.environmentFactory = environmentFactory
        self.scriptingInstaller = scriptingInstaller
    }

    /// Runs the bootstrap at most once per success; later callers (a
    /// dock-icon reopen) join the same task. A previous FAILED attempt is
    /// retried by a new caller.
    func startBootstrapIfNeeded() async {
        if bootstrapTask == nil {
            // Clear the stale error BEFORE creating the task, so a retry
            // does not render the previous attempt's error text.
            startupError = nil
            bootstrapTask = Task { await bootstrap() }
        }
        await bootstrapTask?.value
    }

    /// `attach()` must be called AFTER `engine.start` — it is the explicit
    /// async wiring of the @MainActor event handler; without it the GUI's
    /// wake-up refreshes never happen.
    private func bootstrap() async {
        startupError = nil
        do {
            let environment = try environmentFactory()
            // Session-level default save path: every add path passes an
            // explicit per-add savePath, so this is never the deciding
            // value — it keeps the start honest if a future path omits it.
            let savePath = environment.downloadDirectory
                ?? FileManager.default.homeDirectoryForCurrentUser

            // The load happens BEFORE startSession: the persisted queue
            // limits must reach the session at construction (SessionSettings'
            // maxActive* fields); later Settings-window changes apply live
            // through applyQueueLimits(_:).
            let holder = PreferencesHolder.shared
            let loaded = holder?.store.load() ?? AppPreferences()
            try await environment.startSession(savePath: savePath,
                                               queueLimits: loaded.queueLimits)
            let model = TorrentListViewModel(
                engine: environment.engine,
                savePathProvider: {
                    // Ask-each-time resolves to the Downloads no-panel
                    // fallback here — the AE/panel-less add path ONLY (a
                    // synchronous AE handler must never present a modal
                    // panel).
                    holder?.model.preferences.saveLocation.resolvedDefaultSavePath()
                        ?? AppPreferences.defaultSaveLocation.resolvedDefaultSavePath()
                },
                preferences: loaded,
                preferencesStore: holder?.store,
                // The library lives in the engine's resume directory (one
                // persistence home — TorrentLibrary.swift).
                libraryStore: TorrentLibraryStore(directory: environment.resumeDirectory))
            await model.attach()
            model.startPolling()
            // Guarded off the test path: a hosted XCTest run launches the
            // real app, so an unguarded bootstrap would re-add the user's
            // real library into the test process.
            if !PreferencesHolder.isTestPath {
                await model.restoreLibrary()
            }
            // Wired AFTER the restore, so start()'s synchronous first
            // evaluation sees the restored library and a relaunch with
            // downloading torrents holds immediately. Guarded off the test
            // path: a test-driven torrent must never begin a real system
            // activity assertion in the test process.
            if !PreferencesHolder.isTestPath, let holder {
                let controller = SleepPreventionController(
                    viewModel: model,
                    preferencesModel: holder.model,
                    keeper: SleepAssertionKeeper(
                        runner: SystemSleepAssertionRunner()))
                controller.start()
                sleepController = controller
            }
            // Rides the view model's existing rows publisher — no new
            // timer. Wired AFTER the restore like the sleep controller;
            // guarded off the test path (a test-driven torrent must never
            // mutate the real dock icon).
            if !PreferencesHolder.isTestPath, let holder {
                let badgeController = DockBadgeController(
                    viewModel: model,
                    preferencesModel: holder.model,
                    tile: DockTileBadgeTile())
                badgeController.start()
                dockBadgeController = badgeController
            }
            // Set only after the model is fully live.
            self.environment = environment
            viewModel = model
            scriptingInstaller(model)
        } catch {
            // Shown as text, never a crash; the task slot is cleared so a
            // later window can retry.
            bootstrapTask = nil
            startupError =
                "Could not start the torrent session: \(error.localizedDescription)"
        }
    }

    /// Quit path, called by the app delegate's `applicationShouldTerminate`
    /// hook, which replies to NSApplication when this completes. Never
    /// throws. With no view model (bootstrap never ran or failed) it is an
    /// immediate no-op.
    func persistForTermination() async {
        sleepController?.detach()
        dockBadgeController?.detach()
        guard let model = viewModel else { return }
        await model.persistTorrentStates()
        if let environment {
            do {
                try await environment.engine.saveSessionState()
            } catch {
                // Stderr, never fatal to the quit.
                FileHandle.standardError.write(
                    Data(("AppSessionHolder: session state could not be saved "
                        + "at quit: \(error)\n").utf8))
            }
        }
    }
}