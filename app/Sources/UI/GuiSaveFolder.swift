// LittleTorrent — app layer: the GUI add rule's save-folder resolution
// (extracted from TorrentListView's private 5c methods for the
// default-handler requirement's open-file/open-URL path).
//
// Boundary discipline (2a-Q1(a)): this lives in app/Sources/UI/ and must
// never name a bridge type — only EngineLibtorrent/ touches the bridge.
// It names only the preferences single instance (PreferencesHolder) and
// AppKit/SwiftUI-free platform APIs (NSOpenPanel, AppEnvironment).
//
// WHY THIS IS ONE SHARED RULE (single source, the 5c contract restated):
// every INTERACTIVE GUI add path resolves its save folder the same way —
// the toolbar file-add menu, dropped `.torrent` files, the magnet sheet,
// and (default-handler requirement) items opened via Finder/`open` /
// LaunchServices (TorrentOpenRouter). The rule is piece 5c's / 5d's:
//  - `.folder(url)` — that URL, passed as the EXPLICIT per-add override.
//  - `.askEachTime` — present a folder-chooser NSOpenPanel first; the
//    chosen folder is the explicit override. Cancelling returns nil and
//    the caller SKIPS the add (no error — the user changed their mind).
// The AE/scripting add path NEVER comes through here — it uses the
// provider's no-panel default (resolution 3: a synchronous AE handler
// must never present a modal panel).
//
// The preference is read through the SINGLE-INSTANCE holder
// (`PreferencesHolder.shared` — the same instance the settings scene and
// the bootstrap use). The model's `preferences` copy is always fresh for
// `saveLocation`: the preferences window is its only writer, and every
// window write refreshes the copy (merge-on-write — see
// `PreferencesModel.update(saveLocation:)`). The F9-default fallback
// covers the holder-nil case (test path + uncreatable ephemeral suite —
// effectively unreachable; never fires in production).

import AppKit
import Foundation

// MARK: - The GUI add rule

/// The save-folder resolution shared by ALL interactive GUI add paths
/// (see the file header for the rule and its provenance — piece 5c/5d's
/// `guiSaveFolder`, moved here so the list view and the open-item router
/// consume ONE rule instead of two drifting copies).
@MainActor
enum GuiSaveFolderRule {

    /// Resolves the save folder for one GUI add: the configured folder,
    /// or — under ask-each-time — the user's panel choice. `nil` means
    /// the user cancelled; the caller skips the add silently.
    static func resolve() async -> URL? {
        await resolve(
            saveLocation: PreferencesHolder.shared?.model.preferences.saveLocation
                ?? AppPreferences.defaultSaveLocation,
            presentPanel: choosePanel)
    }

    /// The rule's pure shape — the mode switch with the panel as an
    /// injected step (the test seam, D6 discipline: the unit tests drive
    /// this with recording/ stub panels, so no test can ever present a
    /// real NSOpenPanel or hang on one). Production `resolve()` above is
    /// exactly this with the live preference read and the real panel.
    static func resolve(
        saveLocation: SaveLocation,
        presentPanel: @MainActor () async -> URL?
    ) async -> URL? {
        switch saveLocation {
        case .folder(let url):
            return url
        case .askEachTime:
            return await presentPanel()
        }
    }

    /// Folder chooser for the ask-each-time GUI add path (5c): non-
    /// sandboxed (resolution 1 — no security-scoped bookmarks), modeless
    /// `begin` + continuation (never a modal sheet-on-sheet), nil = user
    /// cancelled.
    static func choosePanel() async -> URL? {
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
}