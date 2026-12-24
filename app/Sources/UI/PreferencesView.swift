// LittleTorrent — app layer: the preferences window (piece 5d).
//
// Boundary discipline (2a-Q1(a)): this lives in app/Sources/UI/ and must
// never name a bridge type — only EngineLibtorrent/ touches the bridge.
// It names only the preferences model/store, AppKit/SwiftUI platform
// APIs, and AppEnvironment's nil-safe Downloads resolution.
//
// Scope (breakdown-5.md §5d): the save-location section ONLY — a control
// choosing "Ask each time" vs "Save to folder" (the current path shown +
// a Choose… button opening a folder NSOpenPanel). Changes persist
// immediately through the shared PreferencesModel's owned-field mutation
// (`update(saveLocation:)` — merge-on-write, the single-source-of-truth
// resolution). Kept minimal: this is the requirement's preferences, not
// a settings framework.
//
// The window binds to the process-wide SINGLE instance
// (PreferencesHolder.shared) — the same one the bootstrap and the GUI add
// rule (guiSaveFolder) use. Non-sandboxed per resolution 1: the panel's
// chosen URL is directly usable — NO security-scoped bookmarks.

import AppKit
import SwiftUI

// MARK: - Preferences window content

/// The Settings scene's content (standard ⌘,): the save-location
/// section bound to the shared preferences instance.
struct PreferencesView: View {
    var body: some View {
        // The shared instance. The Settings scene never opens on a test
        // path (the holder exists there too — over the ephemeral suite —
        // but nothing opens the window); the nil branch keeps the view
        // total for the holder-nil case (PreferencesHolder's doc).
        Group {
            if let holder = PreferencesHolder.shared {
                SaveLocationSection(model: holder.model)
            } else {
                Text("Preferences are unavailable in this run.")
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

// MARK: - Save-location section

/// The save-location controls: the mode picker ("Ask each time" vs "Save
/// to folder") and, in folder mode, the current path + a Choose… button.
/// Every change goes through `PreferencesModel.update(saveLocation:)` —
/// publish + persist immediately (the model's owned field; the toolbar's
/// filter/sort fields are never touched by this window).
private struct SaveLocationSection: View {
    @ObservedObject var model: PreferencesModel

    /// Radio-control proxy for the mode. `SaveLocation` carries a URL
    /// payload, so it cannot serve directly as a Picker tag — the picker
    /// binds to the mode and the binding translates to/from the payload.
    private enum Mode: Hashable {
        case ask
        case folder
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Save location")
                .font(.headline)
            Picker("Save new torrents to:", selection: modeBinding) {
                Text("Ask each time").tag(Mode.ask)
                Text("Save to folder").tag(Mode.folder)
            }
            .pickerStyle(.radioGroup)
            // The current path is shown (and re-choosable) only in folder
            // mode — under ask-each-time the GUI add path presents the
            // chooser per add (5c's guiSaveFolder), so there is no fixed
            // folder to display.
            if case let .folder(url) = model.preferences.saveLocation {
                HStack {
                    Text(url.path)
                        .truncationMode(.middle)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…") { chooseFolder() }
                }
            }
        }
    }

    /// Mode ↔ save-location translation. Selecting "Ask each time"
    /// persists `.askEachTime`; selecting "Save to folder" keeps the
    /// current folder, or lands on the F9 default (Downloads) when the
    /// user was on ask-each-time — refined with Choose….
    private var modeBinding: Binding<Mode> {
        Binding(
            get: {
                if case .folder = model.preferences.saveLocation { return .folder }
                return .ask
            },
            set: { mode in
                switch mode {
                case .ask:
                    model.update(saveLocation: .askEachTime)
                case .folder:
                    if case let .folder(url) = model.preferences.saveLocation {
                        model.update(saveLocation: .folder(url))
                    } else {
                        model.update(saveLocation: AppPreferences.defaultSaveLocation)
                    }
                }
            })
    }

    /// The folder chooser (resolution 1: non-sandboxed — the chosen URL is
    /// directly usable, no security-scoped bookmarks). Non-modal `begin`
    /// (5c's pattern — a modal panel stacked on the Settings window would
    /// fight the window's own modal session); the completion handler hops
    /// back to the main actor for the model update. Cancelling is a silent
    /// no-op (the user changed their mind).
    @MainActor
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder for new torrents"
        // Start where the current folder is, else Downloads.
        if case let .folder(url) = model.preferences.saveLocation {
            panel.directoryURL = url
        } else if let downloads = AppEnvironment.resolveDownloadsDirectory() {
            panel.directoryURL = downloads
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                model.update(saveLocation: .folder(url))
            }
        }
    }
}