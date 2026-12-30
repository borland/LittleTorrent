// LittleTorrent — app layer: the GUI add rule's save-folder resolution.
//
// Boundary discipline: this lives in app/Sources/UI/ and must never name a
// bridge type — only EngineLibtorrent/ touches the bridge. It names only
// the preferences single instance (PreferencesHolder) and AppKit platform
// APIs (NSOpenPanel, AppEnvironment).
//
// TWO RULES, ONE FILE — they differ in WHEN the chooser appears:
//
// 1. `resolve` — the SHARED rule for the passive interactive add paths:
//    dropped `.torrent` files and items opened via Finder/`open` /
//    LaunchServices (TorrentOpenRouter). The rule:
//    - `.folder(url)` — that URL, passed as the EXPLICIT per-add override.
//    - `.askEachTime` — present a folder-chooser NSOpenPanel first; the
//      chosen folder is the explicit override. Cancelling returns nil and
//      the caller SKIPS the add (no error — the user changed their mind).
//
// 2. `resolveForToolbarAdd` — the toolbar "+" menu's two add paths (Add
//    Torrent File…, Add Magnet Link…). These ALWAYS present the chooser,
//    seeded with the configured folder when one is set: the user asked
//    for the ability to pick a non-standard destination inside the add
//    flow, so a fixed-folder preference must not silence the choice —
//    pressing the panel's default button accepts the seed (the fixed
//    folder) in one keystroke. Under `.askEachTime` the seed is nil and
//    the chooser opens on Downloads, exactly what the shared rule's
//    panel already did — same panel, same friction. Cancelling returns
//    nil and the caller skips the add (nothing is added). The choice is
//    PER-ADD ONLY: it never writes back to the preference, which stays
//    the single source of truth for every other add path.
//
// The AE/scripting add path NEVER comes through either rule — it uses
// the provider's no-panel default (a synchronous AE handler must never
// present a modal panel).
//
// The preference is read through the SINGLE-INSTANCE holder
// (`PreferencesHolder.shared` — the same instance the settings scene and
// the bootstrap use). The `AppPreferences.defaultSaveLocation` fallback
// covers the holder-nil case (test path — effectively unreachable; never
// fires in production).

import AppKit
import Foundation

// MARK: - The shared GUI add rule

/// The save-folder resolution shared by the PASSIVE interactive GUI add
/// paths — the list view's drop handler and the open-item router consume
/// ONE rule instead of two drifting copies. The toolbar "+" menu has its
/// own always-asks rule below (`resolveForToolbarAdd`) — see this file's
/// header for why the two differ.
@MainActor
enum GuiSaveFolderRule {

    /// Resolves the save folder for one passive GUI add: the configured
    /// folder, or — under ask-each-time — the user's panel choice. `nil`
    /// means the user cancelled; the caller skips the add silently.
    static func resolve() async -> URL? {
        await resolve(
            saveLocation: PreferencesHolder.shared?.model.preferences.saveLocation
                ?? AppPreferences.defaultSaveLocation,
            presentPanel: { await choosePanel() })
    }

    /// The rule's pure shape — the mode switch with the panel as an
    /// injected step (the test seam: unit tests drive this with stub
    /// panels, so no test can ever present a real NSOpenPanel or hang on
    /// one). Production `resolve()` above is exactly this with the live
    /// preference read and the real panel.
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

    /// Folder chooser for the ask-each-time GUI add path: non-sandboxed
    /// (no security-scoped bookmarks), modeless `begin` + continuation
    /// (never a modal sheet-on-sheet), nil = user cancelled.
    /// `seedFolder` opens the panel inside that folder when set (the
    /// toolbar-add rule's fixed-folder seed); nil opens on Downloads —
    /// the ask-each-time behavior, unchanged.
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

/// The save-folder rule for the toolbar "+" menu's two add paths (see
/// this file's header for WHY it always asks where the shared rule
/// doesn't): the chooser ALWAYS presents, seeded with the fixed folder
/// when the preference names one — Enter accepts the seed, so a
/// fixed-folder user pays one keystroke for the ability to deviate.
/// The choice is per-add only and never writes back to the preference.
@MainActor
extension GuiSaveFolderRule {

    /// Resolves the save folder for one toolbar-add: the chooser's
    /// answer, seeded per `toolbarAddSeedFolder`. `nil` means the user
    /// cancelled; the caller skips the add silently.
    static func resolveForToolbarAdd() async -> URL? {
        await resolveForToolbarAdd(
            saveLocation: PreferencesHolder.shared?.model.preferences.saveLocation
                ?? AppPreferences.defaultSaveLocation,
            presentPanel: { seed in await choosePanel(seedFolder: seed) })
    }

    /// The rule's pure shape — the seed derivation with the panel as an
    /// injected step (the test seam: unit tests drive this with stub
    /// panels, so no test can ever present a real NSOpenPanel or hang on
    /// one). Production `resolveForToolbarAdd()` above is exactly this
    /// with the live preference read and the real panel.
    static func resolveForToolbarAdd(
        saveLocation: SaveLocation,
        presentPanel: @MainActor (_ seedFolder: URL?) async -> URL?
    ) async -> URL? {
        await presentPanel(toolbarAddSeedFolder(saveLocation: saveLocation))
    }

    /// The chooser's opening folder for a toolbar add: the configured
    /// fixed folder (the seed the user can accept in one keystroke), or
    /// nil under ask-each-time — the chooser then opens on its own
    /// Downloads default, exactly what the shared rule's panel did.
    /// Pure and total: no panel, no preferences read, no actor state —
    /// `nonisolated` (the `TorrentOpenRouter.kind(for:)` convention) so
    /// the synchronous unit tests call it directly.
    nonisolated static func toolbarAddSeedFolder(saveLocation: SaveLocation) -> URL? {
        switch saveLocation {
        case .folder(let url):
            return url
        case .askEachTime:
            return nil
        }
    }
}
