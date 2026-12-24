// LittleTorrent — app layer: SwiftUI views (piece 3e).
//
// Boundary discipline (2a-Q1(a)): this lives in app/Sources/UI/ and must
// never name a bridge type — only EngineLibtorrent/ touches the bridge. It
// names only the view model, the frozen Engine value types, and SwiftUI /
// AppKit platform APIs. The engine is consumed strictly as `any TorrentEngine`
// via AppEnvironment — no concrete engine type is named here.
//
// These views are THIN over the view model (breakdown-3.md §3e): no logic
// beyond binding and display. All behavior (add/remove/start/stop semantics,
// refresh, event wake-ups) was proven headlessly in pieces 3b–3d through the
// LT_SELFTEST harness; this file only wires the UI to those methods.
//
// Rows show the torrent NAME (displayName, with the metadata fallback), a
// progress BAR (ProgressView — piece 5c's requirement) and the progress
// TEXT NUMBER (progressText) as the readout beside it (the verified 3c
// formatter is NOT discarded — the bar is the requirement, the number is
// the readout). The List iterates the view model's derived `visibleRows`
// (5b's filter/sort pipeline — `rows` stays raw add-order for the AE
// surface, resolution 7); toolbar controls bind name/status/sort through
// the 5b setters, and dropped `.torrent` files route through the same GUI
// add rule as the toolbar menu (piece 5c).

import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - GUI entry / composition root

/// GUI entry point: bootstraps the composition root and shows the torrent
/// list once the engine is running.
///
/// Bootstrapping is async (`.task` → `bootstrap()`): the session start never
/// blocks the main thread. While bootstrapping a plain text placeholder is
/// shown — it deliberately stays plain text (piece 5c's progress bars are
/// per-row download indicators, not a startup one). A
/// bootstrap failure is shown as text, never a crash.
struct TorrentListContainerView: View {
    /// The view model, created once the engine is running.
    @State private var viewModel: TorrentListViewModel?
    /// Non-nil when bootstrapping failed; shown instead of the list.
    @State private var startupError: String?

    var body: some View {
        Group {
            if let viewModel {
                TorrentListView(viewModel: viewModel)
            } else if let startupError {
                Text(startupError)
                    .padding()
            } else {
                Text("Starting…")
            }
        }
        .frame(minWidth: 480, minHeight: 320)
        .task { await bootstrap() }
    }

    /// Composition root (decision 5/6): resolves the directories through
    /// `AppEnvironment` (GUI path: default resume directory, created if
    /// absent), starts the engine ASYNC, then creates the view model with
    /// the engine (as `any TorrentEngine`), the shared preferences'
    /// save-path provider, and the loaded filter/sort state (piece 5d).
    ///
    /// 🔴 `attach()` is called AFTER `engine.start` — it is the explicit
    /// async wiring of the @MainActor event handler (3b); without it the
    /// GUI's wake-up refreshes never happen.
    @MainActor
    private func bootstrap() async {
        do {
            let environment = try AppEnvironment()
            // The SESSION-level default save path (start-time settings):
            // Downloads, nil-safe with the home-dir fallback (F9). Every
            // add path passes an EXPLICIT per-add savePath — the provider
            // below (AE/scripting adds) or the GUI add rule's panel/
            // preference read (guiSaveFolder) — so this session-level
            // default is never the deciding value; it keeps the start
            // honest if a future path ever omits the option.
            let savePath = environment.downloadDirectory
                ?? FileManager.default.homeDirectoryForCurrentUser
            try await environment.startSession(savePath: savePath)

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
            let holder = PreferencesHolder.shared
            let loaded = holder?.store.load() ?? AppPreferences()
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
                preferencesStore: holder?.store)
            await model.attach()
            model.startPolling()
            viewModel = model
            // Piece 4c: hand the live view model to the scripting AE
            // handler. The forwarder registered at app launch (see
            // Scripting/ScriptingRegistration.swift) routes events here
            // from now on; before this line it answers "still starting up".
            ScriptingAEForwarder.shared.installHandler(
                ScriptingEventHandler(commands: ScriptingCommands(viewModel: model)))
        } catch {
            startupError =
                "Could not start the torrent session: \(error.localizedDescription)"
        }
    }
}

// MARK: - Torrent list

/// The torrent list: one row per torrent (name + progress bar + progress
/// text), toolbar filter/sort controls bound through the 5b setters
/// (piece 5c), a toolbar "+" add menu (decision 3), `.torrent`
/// drag-and-drop (piece 5c), and a per-row context menu (decision 4).
/// The List iterates `viewModel.visibleRows` — the DERIVED, filtered and
/// sorted display list (resolution 7: `rows` itself stays raw add-order
/// for the AE `list`/`count` surface).
struct TorrentListView: View {
    @ObservedObject var viewModel: TorrentListViewModel

    /// Drives the throwaway magnet-link sheet (step 5 owns its polish).
    @State private var showsMagnetSheet = false
    /// Last action failure's message, shown in an alert; nil when there is
    /// nothing to show.
    @State private var actionError: String?

    var body: some View {
        // Piece 5c: the List iterates the view model's derived `visibleRows`
        // (always fresh — the three @Published filter/sort properties drive
        // re-renders). NEVER `rows` here: `rows` stays raw add-order so the
        // AE surface is unaffected by the display filters (resolution 7).
        List(viewModel.visibleRows) { row in
            TorrentRowView(row: row)
                .contextMenu {
                    // Enablement binds to the TorrentRow extension's derived
                    // properties (RowPresentation.swift) — never re-derived
                    // here. Both are false while the row's state is nil.
                    Button("Start") {
                        perform { try await viewModel.start(id: row.id) }
                    }
                    .disabled(!row.startEnabled)
                    Button("Stop") {
                        perform { try await viewModel.stop(id: row.id) }
                    }
                    .disabled(!row.stopEnabled)
                    Divider()
                    Button("Remove") {
                        perform { try await viewModel.remove(id: row.id, deleteFiles: false) }
                    }
                    Button("Remove & Delete Files") {
                        perform { try await viewModel.remove(id: row.id, deleteFiles: true) }
                    }
                }
        }
        // Piece 5c: drag-and-drop of `.torrent` files (3e's recorded
        // unbuilt alternative). Non-`.torrent` drops are ignored silently —
        // never a crash. Each handled file routes through the SAME add rule
        // as the toolbar menu (guiSaveFolder).
        .dropDestination(for: URL.self) { droppedURLs, _ in
            let torrentURLs = droppedURLs.filter { isTorrentFile($0) }
            guard !torrentURLs.isEmpty else { return false }
            // The action closure is nonisolated; all view-model work and
            // panel presentation hop back to the main actor.
            Task { @MainActor in
                await handleDroppedTorrents(torrentURLs)
            }
            return true
        }
        .toolbar {
            // Piece 5c filter/sort controls — thin bindings through the 5b
            // setters (setNameFilter/setStatusFilter/setRowSort publish AND
            // write through; never property assignment). A toolbar TextField
            // rather than `.searchable`: the window has no navigation
            // container, so `.searchable` would not render (executor's
            // latitude — breakdown-5.md §5c).
            ToolbarItem(placement: .navigation) {
                TextField("Filter by name", text: nameFilterBinding)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 170)
            }
            ToolbarItem {
                Picker("Status", selection: statusFilterBinding) {
                    Text("All").tag(TorrentStatusFilter.all)
                    Text("Active").tag(TorrentStatusFilter.active)
                    Text("Downloading").tag(TorrentStatusFilter.downloading)
                    Text("Seeding").tag(TorrentStatusFilter.seeding)
                    Text("Paused").tag(TorrentStatusFilter.paused)
                    Text("Queued").tag(TorrentStatusFilter.queued)
                    Text("Checking").tag(TorrentStatusFilter.checking)
                    Text("Fetching metadata").tag(TorrentStatusFilter.fetchingMetadata)
                }
            }
            ToolbarItem {
                Picker("Sort", selection: rowSortBinding) {
                    Text("Add order").tag(RowSort.none)
                    Text("Name").tag(RowSort.name)
                    Text("Progress").tag(RowSort.progress)
                    Text("State").tag(RowSort.state)
                }
            }
            // The "+" menu (decision 3). Wrapped in a ToolbarItem: a bare
            // Menu only compiled in `.toolbar` via the disfavored View
            // overload when it was the SOLE item; in a multi-item builder
            // the TupleContent must be ToolbarContent, which a bare Menu is
            // not. `.automatic` keeps its previous default placement.
            ToolbarItem {
                Menu {
                    Button("Add Torrent File…") { addTorrentFiles() }
                    Button("Add Magnet Link…") { showsMagnetSheet = true }
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $showsMagnetSheet) {
            MagnetLinkSheet { link in
                addMagnetGUI(link)
            }
        }
        .alert(
            actionError ?? "LittleTorrent",
            isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )
        ) {
            Button("OK") { actionError = nil }
        }
    }

    /// Runs a view-model operation and surfaces a failure as the alert.
    /// Success needs no view-side handling: the view model mutates `rows`
    /// on the main actor and the List re-renders.
    private func perform(_ operation: @escaping () async throws -> Void) {
        Task {
            do {
                try await operation()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    // MARK: Filter/sort control bindings (piece 5c)

    /// Bindings for the toolbar controls. The setters are the 5b methods —
    /// they publish AND write through to the injected PreferencesStore
    /// (nil in 5c: the bootstrap wires the store in 5d, so in 5c these only
    /// publish — visibleRows updates; persistence is 5d's, a clean split,
    /// not a defect). NEVER assign the view model's properties directly.
    private var nameFilterBinding: Binding<String> {
        Binding(get: { viewModel.nameFilter },
                set: { viewModel.setNameFilter($0) })
    }

    private var statusFilterBinding: Binding<TorrentStatusFilter> {
        Binding(get: { viewModel.statusFilter },
                set: { viewModel.setStatusFilter($0) })
    }

    private var rowSortBinding: Binding<RowSort> {
        Binding(get: { viewModel.rowSort },
                set: { viewModel.setRowSort($0) })
    }

    // MARK: GUI add rule — save location (piece 5c)

    /// The save folder for a GUI add (breakdown-5.md resolution 3), shared
    /// by ALL THREE GUI add paths — the toolbar file-add menu, dropped
    /// files, and the magnet sheet ("GUI add paths present a folder chooser
    /// before adding" covers the magnet path too):
    ///  - `.folder(url)` — that URL, passed as the EXPLICIT per-add
    ///    override. Identical to what 5d's provider will resolve from the
    ///    same preference (explicit wins, so the behavior is stable across
    ///    5d's bootstrap switch to the provider form).
    ///  - `.askEachTime` — present a folder-chooser NSOpenPanel first; the
    ///    chosen folder is the explicit override. Cancelling returns nil
    ///    and the caller SKIPS the add (no error — the user changed their
    ///    mind).
    ///
    /// Piece 5d: the preference is read through the SINGLE-INSTANCE holder
    /// (`PreferencesHolder.shared` — the same instance the settings scene
    /// and the bootstrap use; 5c's throwaway `PreferencesStore()` read is
    /// retired). The model's `preferences` copy is always fresh for
    /// `saveLocation`: the preferences window is its only writer, and
    /// every window write refreshes the copy (merge-on-write — see
    /// `PreferencesModel.update(saveLocation:)`). The F9-default fallback
    /// covers the holder-nil case (test path + uncreatable ephemeral
    /// suite — effectively unreachable; never fires in production). The
    /// AE/scripting add path NEVER comes through here — it uses the
    /// provider's no-panel default (resolution 3: a synchronous AE handler
    /// must never present a modal panel).
    @MainActor
    private func guiSaveFolder() async -> URL? {
        switch PreferencesHolder.shared?.model.preferences.saveLocation
            ?? AppPreferences.defaultSaveLocation {
        case .folder(let url):
            return url
        case .askEachTime:
            return await chooseSaveFolderPanel()
        }
    }

    /// Folder chooser for the ask-each-time GUI add path (5c): non-sandboxed
    /// (resolution 1 — no security-scoped bookmarks), modeless `begin` +
    /// continuation (never a modal sheet-on-sheet), nil = user cancelled.
    @MainActor
    private func chooseSaveFolderPanel() async -> URL? {
        await withCheckedContinuation {
            (continuation: CheckedContinuation<URL?, Never>) in
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = "Save Here"
            panel.message = "Choose where to save the torrent"
            if let downloads = AppEnvironment.resolveDownloadsDirectory() {
                panel.directoryURL = downloads
            }
            panel.begin { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
        }
    }

    /// Handles dropped URLs that passed the `.torrent` check: the same add
    /// rule as the toolbar menu (`guiSaveFolder`), the same error
    /// surfacing. Unreadable files are skipped silently; a cancelled
    /// ask-each-time panel skips that file silently.
    @MainActor
    private func handleDroppedTorrents(_ urls: [URL]) async {
        for url in urls {
            guard let data = try? Data(contentsOf: url) else { continue }
            guard let savePath = await guiSaveFolder() else { continue }
            do {
                _ = try await viewModel.add(torrentData: data, savePath: savePath)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    /// Whether a dropped URL is a `.torrent` file. The 3e trap:
    /// `UTType(filenameExtension:)` returns an OPTIONAL — rather than
    /// resolve it (and own its nil path), compare the plain file extension:
    /// total, deterministic, never a crash. Non-`.torrent` drops
    /// (including directories and non-file payloads) are ignored silently.
    private func isTorrentFile(_ url: URL) -> Bool {
        url.pathExtension.caseInsensitiveCompare("torrent") == .orderedSame
    }

    /// Magnet add through the GUI rule (piece 5c): the sheet confirms the
    /// link; the save folder then comes from `guiSaveFolder` — under
    /// ask-each-time the chooser presents before the add. The
    /// AE/scripting magnet path never comes through here (resolution 3).
    private func addMagnetGUI(_ link: String) {
        Task { @MainActor in
            guard let savePath = await guiSaveFolder() else { return }
            perform { try await viewModel.addMagnet(link: link, savePath: savePath) }
        }
    }

    /// "Add Torrent File…" (decision 3): NSOpenPanel restricted to
    /// `.torrent`, multiple selection allowed, defaulting to the Downloads
    /// folder. Each chosen file's contents go to `add(torrentData:savePath:)`
    /// — the save folder comes from the GUI add rule (`guiSaveFolder`,
    /// piece 5c: ask-each-time presents the folder chooser first).
    private func addTorrentFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if let downloads = AppEnvironment.resolveDownloadsDirectory() {
            panel.directoryURL = downloads
        }
        // UTType(filenameExtension:) returns an OPTIONAL — if it cannot be
        // resolved, fall back to no type filter rather than crash
        // (executor-risk note).
        if let torrentType = UTType(filenameExtension: "torrent") {
            panel.allowedContentTypes = [torrentType]
        }
        panel.begin { response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor in
                for url in urls {
                    guard let data = try? Data(contentsOf: url) else { continue }
                    // GUI add rule (piece 5c): ask-each-time presents the
                    // folder chooser; cancelling skips this file silently.
                    guard let savePath = await guiSaveFolder() else { continue }
                    do {
                        _ = try await viewModel.add(torrentData: data, savePath: savePath)
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
            }
        }
    }
}

// MARK: - Row

/// One list row: the torrent's display name, a progress BAR (piece 5c's
/// requirement), and the progress TEXT readout beside it — the verified 3c
/// `progressText` formatter is NOT discarded (the bar is the requirement,
/// the number is the readout).
struct TorrentRowView: View {
    let row: TorrentRow

    var body: some View {
        HStack {
            Text(row.displayName)
            Spacer()
            // `TorrentRow.progress` is the engine's 0.0...1.0 fraction —
            // exactly ProgressView(value:)'s domain (total defaults to 1.0).
            ProgressView(value: row.progress)
                .frame(width: 120)
            Text(row.progressText)
                .monospacedDigit()
        }
    }
}

// MARK: - Magnet sheet

/// Throwaway-simple magnet-link entry sheet (decision 3): one text field,
/// Add/Cancel. Step 5 owns the polish.
struct MagnetLinkSheet: View {
    /// Called with the trimmed link when the user confirms a non-empty
    /// entry. The caller dispatches the view-model call.
    let onAdd: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var link = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Magnet Link")
                .font(.headline)
            TextField("magnet:?xt=urn:btih:…", text: $link)
                .textFieldStyle(.roundedBorder)
                .frame(width: 420)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add") {
                    let trimmed = link.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    dismiss()
                    onAdd(trimmed)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(link.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding()
    }
}