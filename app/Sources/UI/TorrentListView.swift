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
// Rows show the torrent NAME (displayName, with the metadata fallback) and
// progress as a TEXT NUMBER (progressText). There is deliberately NO
// progress-bar control anywhere here — bars are step 5.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - GUI entry / composition root

/// GUI entry point: bootstraps the composition root and shows the torrent
/// list once the engine is running.
///
/// Bootstrapping is async (`.task` → `bootstrap()`): the session start never
/// blocks the main thread. While bootstrapping a plain text placeholder is
/// shown — deliberately not a progress-bar control (bars are step 5). A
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
    /// the engine (as `any TorrentEngine`) and the Downloads save path.
    ///
    /// 🔴 `attach()` is called AFTER `engine.start` — it is the explicit
    /// async wiring of the @MainActor event handler (3b); without it the
    /// GUI's wake-up refreshes never happen.
    @MainActor
    private func bootstrap() async {
        do {
            let environment = try AppEnvironment()
            // Torrents save into the user's Downloads folder (requirement).
            // AppEnvironment resolves it nil-safe; if it is ever unresolvable
            // we fall back to the home directory rather than crash — the
            // resolution failure is reported by AppEnvironment, not here.
            let savePath = environment.downloadDirectory
                ?? FileManager.default.homeDirectoryForCurrentUser
            try await environment.startSession(savePath: savePath)
            let model = TorrentListViewModel(
                engine: environment.engine, savePath: savePath)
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

/// The torrent list: one row per torrent (name + progress text), a toolbar
/// "+" add menu (decision 3), and a per-row context menu (decision 4).
struct TorrentListView: View {
    @ObservedObject var viewModel: TorrentListViewModel

    /// Drives the throwaway magnet-link sheet (step 5 owns its polish).
    @State private var showsMagnetSheet = false
    /// Last action failure's message, shown in an alert; nil when there is
    /// nothing to show.
    @State private var actionError: String?

    var body: some View {
        List(viewModel.rows) { row in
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
        .toolbar {
            Menu {
                Button("Add Torrent File…") { addTorrentFiles() }
                Button("Add Magnet Link…") { showsMagnetSheet = true }
            } label: {
                Image(systemName: "plus")
            }
        }
        .sheet(isPresented: $showsMagnetSheet) {
            MagnetLinkSheet { link in
                perform { try await viewModel.addMagnet(link: link) }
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

    /// "Add Torrent File…" (decision 3): NSOpenPanel restricted to
    /// `.torrent`, multiple selection allowed, defaulting to the Downloads
    /// folder. Each chosen file's contents go to `add(torrentData:)`.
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
            for url in panel.urls {
                guard let data = try? Data(contentsOf: url) else { continue }
                Task { @MainActor in
                    do {
                        _ = try await viewModel.add(torrentData: data)
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
            }
        }
    }
}

// MARK: - Row

/// One list row: the torrent's display name and its progress as a text
/// number. No progress bar (step 5).
struct TorrentRowView: View {
    let row: TorrentRow

    var body: some View {
        HStack {
            Text(row.displayName)
            Spacer()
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