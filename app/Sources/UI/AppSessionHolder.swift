// LittleTorrent — app layer: the process-wide app session (improvement 1).
//
// WHY THIS FILE EXISTS (the blank-window fix). The composition root used to
// live INSIDE the window: `TorrentListContainerView` held the view model in
// `@State` and ran `bootstrap()` from its `.task`. `@State` is window-
// scoped — closing the main window destroyed it, and re-activating the app
// (dock icon) built a NEW window whose `.task` bootstrapped a FRESH
// `AppEnvironment` (a second `LibTorrentEngine`, a second empty view model)
// and re-pointed the scripting AE handler at it. The reopened window was
// therefore blank: it had lost track of the session that was still running.
//
// The correction follows the two existing single-instance precedents —
// `ScriptingAEForwarder.shared` (4c) and `PreferencesHolder` (5d, F7: "a
// static holder created on first use, retained for the process lifetime"):
// the bootstrapped app state (engine session + view model) lives HERE, in a
// process-wide singleton, and the window view becomes a thin observer that
// calls `startBootstrapIfNeeded()`. Closing the window now tears down only
// the view: the singleton retains the view model (and through it the
// engine), so downloads keep running; reopening the window re-observes the
// SAME state — torrents, progress, filter/sort — instead of bootstrapping
// again. Bootstrap is idempotent: the first caller runs it, every later
// caller (a dock-icon reopen) joins the same task and observes the
// published state.

import Foundation

/// The process-wide owner of the app's bootstrapped session state: the
/// view model (and through it the engine session), plus the bootstrap
/// outcome (success or the startup error to show).
///
/// `@MainActor` throughout — bootstrap, the view model it creates, and the
/// published state are all main-actor (the engine event handler is a
/// @MainActor closure; the view model is @MainActor).
@MainActor
final class AppSessionHolder: ObservableObject {

    /// The single instance the GUI binds to — created on first use, retained
    /// for the process lifetime (the F7 precedent).
    static let shared = AppSessionHolder()

    /// The view model, non-nil once bootstrap has succeeded. Published so
    /// every open window re-renders when bootstrap completes (a window that
    /// opens while bootstrap is still running shows "Starting…" until then).
    @Published private(set) var viewModel: TorrentListViewModel?

    /// Non-nil when bootstrapping failed; the window shows it instead of the
    /// list. Never a crash.
    @Published private(set) var startupError: String?

    /// The torrent whose properties the Properties sub-window shows
    /// (Properties requirement), or nil when no properties has been invoked
    /// yet — including after a relaunch that restored the window (the
    /// target is deliberately NOT persisted: a restored window shows the
    /// honest "No torrent selected" state instead of guessing). The window's
    /// content FOLLOWS this: invoking Properties again switches it (the
    /// single-window mechanism and its SDK evidence are documented in
    /// TorrentPropertiesView.swift's header). Set by the list view's
    /// Properties actions immediately before openWindow.
    @Published private(set) var propertiesTargetID: TorrentID?

    /// Sets the Properties sub-window's target torrent. The list view calls
    /// this right before `openWindow(id:)` — target first, then open (the
    /// window reads the published target when it (re)renders).
    func setPropertiesTarget(_ id: TorrentID) {
        propertiesTargetID = id
    }

    /// The engine-side handle for `id` — the Properties sub-window's ONLY
    /// path to per-torrent data (frozen protocol only; boundary discipline:
    /// no concrete engine, no bridge). nil when the session is not up yet
    /// (bootstrap incomplete — a restored window on a cold launch) or the
    /// id is unknown (removed / never added); the properties model treats
    /// both as `.absent` and keeps polling (self-healing — see
    /// TorrentPropertiesModel's refresh contract).
    func torrent(id: TorrentID) async -> (any Torrent)? {
        guard let environment else { return nil }
        return await environment.engine.torrent(id: id)
    }

    /// Applies queue limits to the LIVE session (2026-12-27
    /// queue-management enhancement) — the Settings window's queue section
    /// calls this after persisting the change through the preferences
    /// model. The engine applies them immediately (libtorrent re-runs its
    /// queue manager on the settings change — see the TorrentEngine
    /// protocol's `setQueueLimits` doc); no restart.
    ///
    /// No-op when the session is not up (bootstrap incomplete or failed —
    /// the same "no fact yet" posture as `torrent(id:)`): the change is
    /// ALREADY persisted by then, so the next launch's construction applies
    /// it. Not @MainActor-guarded against the test path beyond the existing
    /// discipline: no test drives the Settings window, and on the test path
    /// the engine is the caller's injected double (AppSessionHolderTests)
    /// or the real engine over the holder's own bootstrap (hosted run —
    /// nothing opens the window there).
    func applyQueueLimits(_ limits: QueueLimits) async {
        guard let environment else { return }
        await environment.engine.setQueueLimits(limits)
    }

    /// The composition root factory. Injected for tests (a FakeEngine over
    /// a temp resume directory); production uses the real one.
    private let environmentFactory: @MainActor () throws -> AppEnvironment

    /// Hands the bootstrapped view model to the scripting AE forwarder.
    /// Injected for tests (a recording closure); production installs the
    /// real handler (piece 4c).
    private let scriptingInstaller: @MainActor (TorrentListViewModel) -> Void

    /// The in-flight (or completed) bootstrap task, or nil when bootstrap
    /// has not been started (or failed and may be retried by a new window —
    /// the per-window-retry semantics the pre-fix code had, since every new
    /// window ran its own bootstrap).
    private var bootstrapTask: Task<Void, Never>?

    /// The bootstrapped environment, retained for the process lifetime —
    /// the quit/restart persistence requirement's termination hook
    /// (`persistForTermination`) needs the session's engine (for
    /// `saveSessionState()`) after bootstrap completes. Nil until bootstrap
    /// succeeds; the hook is a no-op on nil (nothing to persist).
    private var environment: AppEnvironment?

    /// The sleep-prevention watcher (enhancement, 2026-12-27), or nil when
    /// not wired: the test path (the F12 guard in `bootstrap` — a
    /// test-driven torrent must never mutate the test process's power-
    /// management state) or the holder-nil case. Retained for the PROCESS
    /// LIFETIME like the rest of the session: the assertion must survive
    /// the main window closing (req-1's windowless-download semantics —
    /// see SleepPreventionController's doc). Released on the quit path by
    /// `persistForTermination` (no-op on nil).
    private var sleepController: SleepPreventionController?

    /// The dock-badge overlay controller (enhancement, 2026-12-27: "Add
    /// overlays over the dock icon, like Transmission does..."), or nil
    /// when not wired: the test path (the F12 guard in `bootstrap` — a
    /// hosted XCTest run launches the REAL app, so a test-driven torrent
    /// must never mutate the real dock icon) or a failed bootstrap.
    /// Retained for the PROCESS LIFETIME like the sleep controller: the
    /// badge must survive the main window closing — showing speeds while
    /// the app runs but is not visible on-screen is the requirement's
    /// whole point (see DockBadgeController's doc). Torn down on the quit
    /// path by `persistForTermination` (no-op on nil).
    private var dockBadgeController: DockBadgeController?

    init(
        environmentFactory: @escaping @MainActor () throws -> AppEnvironment = {
            try AppEnvironment()
        },
        scriptingInstaller: @escaping @MainActor (TorrentListViewModel) -> Void = { model in
            // Piece 4c: hand the live view model to the scripting AE
            // handler. The forwarder registered at app launch (see
            // Scripting/ScriptingRegistration.swift) routes events here
            // from now on; before this line it answers "still starting up".
            ScriptingAEForwarder.shared.installHandler(
                ScriptingEventHandler(commands: ScriptingCommands(viewModel: model)))
        }
    ) {
        self.environmentFactory = environmentFactory
        self.scriptingInstaller = scriptingInstaller
    }

    /// Runs the composition-root bootstrap AT MOST ONCE per success. The
    /// first caller starts it and awaits it; every later caller (a
    /// dock-icon reopen after the last window closed) joins the SAME task
    /// and returns as soon as it completes — the published
    /// `viewModel`/`startupError` tell the window what to show.
    ///
    /// If a previous attempt FAILED (`bootstrapTask` reset to nil in the
    /// catch), a new caller retries — matching the pre-fix behavior where
    /// every new window ran its own bootstrap.
    func startBootstrapIfNeeded() async {
        if bootstrapTask == nil {
            // Clear the stale error BEFORE creating the task: a reopened
            // window (retry after a failure) would otherwise render the
            // previous attempt's error text until the new task's first
            // line runs.
            startupError = nil
            bootstrapTask = Task { await bootstrap() }
        }
        await bootstrapTask?.value
    }

    /// Composition root (decision 5/6, moved here from the container view's
    /// `@State`-scoped bootstrap — see the file header): resolves the
    /// directories through `AppEnvironment` (GUI path: default resume
    /// directory, created if absent), starts the engine ASYNC, then creates
    /// the view model with the engine (as `any TorrentEngine`), the shared
    /// preferences' save-path provider, and the loaded filter/sort state
    /// (piece 5d).
    ///
    /// 🔴 `attach()` is called AFTER `engine.start` — it is the explicit
    /// async wiring of the @MainActor event handler (3b); without it the
    /// GUI's wake-up refreshes never happen.
    private func bootstrap() async {
        startupError = nil
        do {
            let environment = try environmentFactory()
            // The SESSION-level default save path (start-time settings):
            // Downloads, nil-safe with the home-dir fallback (F9). Every
            // add path passes an EXPLICIT per-add savePath — the provider
            // below (AE/scripting adds) or the GUI add rule's panel/
            // preference read (guiSaveFolder) — so this session-level
            // default is never the deciding value; it keeps the start
            // honest if a future path ever omits the option.
            let savePath = environment.downloadDirectory
                ?? FileManager.default.homeDirectoryForCurrentUser

            // Piece 5d: composition wiring (F5). The single instance
            // (PreferencesHolder — the settings scene, this bootstrap, and
            // guiSaveFolder all share it) is the preferences source of
            // truth: load AppPreferences through its store, inject the
            // save-path provider that reads the shared model's LIVE
            // saveLocation at add time (never cached — 5b's provider
            // liveness), seed the view model's filter/sort state from the
            // loaded preferences, and inject the store so the 5c setters
            // write through (persisted changes, not publish-only).
            //
            // The holder is nil only on the test path when the ephemeral
            // suite could not be created (PreferencesHolder's doc) —
            // effectively unreachable; the F9-default fallback below keeps
            // the wiring total and never fires in production.
            //
            // 🔴 The load happens BEFORE startSession (2026-12-27
            // queue-management enhancement): the PERSISTED queue limits
            // must reach the session at CONSTRUCTION (SessionSettings'
            // maxActive* fields — the engine applies them into libtorrent's
            // settings pack at start), so the loaded value feeds
            // startSession below. Later changes from the Settings window
            // apply LIVE through applyQueueLimits(_:) instead.
            let holder = PreferencesHolder.shared
            let loaded = holder?.store.load() ?? AppPreferences()
            try await environment.startSession(savePath: savePath,
                                               queueLimits: loaded.queueLimits)
            let model = TorrentListViewModel(
                engine: environment.engine,
                savePathProvider: {
                    // Ask-each-time resolves HERE to the Downloads no-panel
                    // fallback — the AE/panel-less add path ONLY
                    // (resolution 3: a synchronous AE handler must never
                    // present a modal panel). The GUI's ask flow goes
                    // through 5c's panel + explicit override
                    // (guiSaveFolder), never through this provider.
                    holder?.model.preferences.saveLocation.resolvedDefaultSavePath()
                        ?? AppPreferences.defaultSaveLocation.resolvedDefaultSavePath()
                },
                preferences: loaded,
                preferencesStore: holder?.store,
                // Quit/restart persistence: the library lives in the
                // engine's resume directory (one persistence home — see
                // TorrentLibrary.swift). Every add/remove/state mutation is
                // mirrored here from now on.
                libraryStore: TorrentLibraryStore(directory: environment.resumeDirectory))
            await model.attach()
            model.startPolling()
            // Quit/restart persistence, restore side: re-add the persisted
            // library so the list (and each torrent's state) survives the
            // restart. 🔴 GUARDED OFF THE TEST PATH (the PreferencesHolder
            // F12 discipline): a hosted XCTest run launches the REAL app,
            // so an unguarded bootstrap would re-add the user's REAL
            // library into the test process. The detection is the same
            // three-signal one PreferencesHolder.isTestPath documents
            // (LT_SELFTEST / XCTestBundleInjectPath / XCTestCase
            // registered). The restore LOGIC itself is unit-tested
            // directly (TorrentListViewModel.restoreLibrary over a temp
            // store) and integration-tested by the `library` selftest —
            // the guard only keeps the harness out of the user's real
            // Application Support directory.
            if !PreferencesHolder.isTestPath {
                await model.restoreLibrary()
            }
            // Sleep prevention (enhancement, 2026-12-27): the PROCESS-WIDE
            // watcher (SleepPrevention.swift) — retained here for the
            // process lifetime so the assertion survives the main window
            // closing (downloads keep running windowless, req-1). Wired
            // AFTER the restore above: `start()`'s synchronous first
            // evaluation then sees the RESTORED library, so a relaunch with
            // downloading torrents holds the assertion immediately.
            // 🔴 GUARDED OFF THE TEST PATH (the same F12 discipline as the
            // restore guard above): a hosted XCTest run launches the REAL
            // app, so a test-driven torrent must never begin a real system
            // activity assertion in the test process. The watcher's logic
            // is unit-tested directly (SleepPreventionTests) with a
            // recording fake runner instead.
            if !PreferencesHolder.isTestPath, let holder {
                let controller = SleepPreventionController(
                    viewModel: model,
                    preferencesModel: holder.model,
                    keeper: SleepAssertionKeeper(
                        runner: SystemSleepAssertionRunner()))
                controller.start()
                sleepController = controller
            }
            // Dock-badge overlay (enhancement, 2026-12-27): the
            // PROCESS-WIDE controller (DockBadge.swift) — retained here
            // for the process lifetime so the badge survives the main
            // window closing (the requirement: "see if the app is doing
            // anything when it is running but not visible on-screen").
            // It rides the view model's EXISTING rows publisher — no new
            // timer (the idle-CPU hard constraint). Wired AFTER the
            // restore above like the sleep controller, so a relaunch
            // mid-transfer shows the badge on start()'s synchronous first
            // evaluation as soon as rates land.
            // 🔴 GUARDED OFF THE TEST PATH (the same F12 discipline as
            // the two guards above): a hosted XCTest run launches the
            // REAL app, so a test-driven torrent must never mutate the
            // real dock icon. The controller's logic is unit-tested
            // directly (DockBadgeTests) with a recording fake tile
            // instead.
            if !PreferencesHolder.isTestPath {
                let badgeController = DockBadgeController(
                    viewModel: model,
                    tile: DockTileBadgeTile())
                badgeController.start()
                dockBadgeController = badgeController
            }
            // Retain the environment for persistForTermination (session-
            // state save at quit). Set only after the model is fully live.
            self.environment = environment
            viewModel = model
            scriptingInstaller(model)
        } catch {
            // A failure is shown as text, never a crash — and the task slot
            // is cleared so a LATER window can retry (the pre-fix
            // per-window-retry semantics).
            bootstrapTask = nil
            startupError =
                "Could not start the torrent session: \(error.localizedDescription)"
        }
    }

    /// The quit path (quit/restart persistence requirement): persists
    /// everything the next launch needs, then returns. Called by the app
    /// delegate's `applicationShouldTerminate` hook (ScriptingRegistration
    /// .swift), which replies to NSApplication when this completes — the
    /// app is gone the instant the reply lands, per the no-daemon decision.
    ///
    /// Never throws and is bounded by construction:
    ///  - the view model's `persistTorrentStates()` writes the library
    ///    (refreshed states) and requests fresh resume blobs under its own
    ///    budget;
    ///  - `saveSessionState()` is the engine's synchronous session-state
    ///    write (settings + DHT cache — fast; a failure is logged to
    ///    stderr, never fatal to the quit — the recorded preference
    ///    durability finding applies: the value of the QUIT path is that
    ///    the writes COMPLETED before exit, and a file write that returns
    ///    has completed).
    /// With no view model (bootstrap never ran or failed) there is nothing
    /// to persist — an immediate no-op.
    func persistForTermination() async {
        // Sleep prevention (enhancement, 2026-12-27): release the
        // activity assertion at quit — the SDK header's rule ("be sure not
        // to forget to end activities that disable sleep") made explicit,
        // though the process exit would drop it anyway. No-op when the
        // watcher was never wired (test path / failed bootstrap).
        sleepController?.detach()
        // Dock-badge overlay (enhancement, 2026-12-27): tear the overlay
        // down at quit — the system renders the plain dock icon again
        // (DockBadgeController.detach; idempotent, never throws). No-op
        // when the controller was never wired (test path / failed
        // bootstrap).
        dockBadgeController?.detach()
        guard let model = viewModel else { return }
        await model.persistTorrentStates()
        if let environment {
            do {
                try await environment.engine.saveSessionState()
            } catch {
                // Stderr, never fatal to the quit (the engine's own
                // logPersistenceFailure discipline).
                FileHandle.standardError.write(
                    Data(("AppSessionHolder: session state could not be saved "
                        + "at quit: \(error)\n").utf8))
            }
        }
    }
}