// LittleTorrent — app layer: the GUI add rule's save-folder resolution.
// UI code here must never name a bridge type.
//
// Two rules, differing in WHEN the chooser appears:
//
// 1. `resolve` — passive interactive adds (dropped .torrent files,
//    Finder/open items). `.folder` uses that URL; `.askEachTime` presents
//    a folder-chooser panel. Cancelling returns nil and the caller skips
//    the add silently (the user changed their mind).
//
// 2. `resolveForToolbarAdd` — the toolbar "+" menu. ALWAYS presents the
//    chooser, seeded with the configured folder when set: a fixed-folder
//    preference must not silence the choice, and Enter accepts the seed
//    in one keystroke. The choice is per-add only and never writes back
//    to the preference.
//
// The AE/scripting add path never comes through either rule — a
// synchronous AE handler must never present a modal panel.

import AppKit
import Foundation

// MARK: - The shared GUI add rule

@MainActor
enum GuiSaveFolderRule {

    /// nil means the user cancelled; the caller skips the add silently.
    static func resolve() async -> URL? {
        await resolve(
            saveLocation: PreferencesHolder.shared?.model.preferences.saveLocation
                ?? AppPreferences.defaultSaveLocation,
            presentPanel: { await choosePanel() })
    }

    /// Test seam: the panel is injected, so tests never present a real
    /// NSOpenPanel.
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

    /// Non-sandboxed (no security-scoped bookmarks), modeless `begin` +
    /// continuation (never a modal sheet-on-sheet), nil = user cancelled.
    static func choosePanel(seedFolder: URL? = nil) async -> URL? {
        await withCheckedContinuation {
            (continuation: CheckedContinuation<URL?, Never>) in
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = "Save Here"
            panel.message = "Choose where to save the torrent"
            let initial = seedFolder
                ?? AppEnvironment.resolveDownloadsDirectory()
            if let initial {
                panel.directoryURL = initial
            }
            panel.begin { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
        }
    }
}

// MARK: - The toolbar "+"-add rule

@MainActor
extension GuiSaveFolderRule {

    static func resolveForToolbarAdd() async -> URL? {
        await resolveForToolbarAdd(
            saveLocation: PreferencesHolder.shared?.model.preferences.saveLocation
                ?? AppPreferences.defaultSaveLocation,
            presentPanel: { seed in await choosePanel(seedFolder: seed) })
    }

    /// Test seam: the panel is injected, so tests never present a real
    /// NSOpenPanel.
    static func resolveForToolbarAdd(
        saveLocation: SaveLocation,
        presentPanel: @MainActor (_ seedFolder: URL?) async -> URL?
    ) async -> URL? {
        await presentPanel(toolbarAddSeedFolder(saveLocation: saveLocation))
    }

    /// The configured fixed folder, or nil under ask-each-time (the
    /// chooser then opens on its Downloads default).
    nonisolated static func toolbarAddSeedFolder(saveLocation: SaveLocation) -> URL? {
        switch saveLocation {
        case .folder(let url):
            return url
        case .askEachTime:
            return nil
        }
    }
}
