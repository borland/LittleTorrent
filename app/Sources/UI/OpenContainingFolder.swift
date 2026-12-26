// LittleTorrent — app layer: "Open Containing Folder" (enhancement,
// improvements context — 2026-12-27): the pure rule + folder resolution
// behind BOTH entry points — the list's selection-aware context menu and
// the toolbar icon (TorrentListView.swift wires them; this file holds no
// platform call).
//
// Boundary discipline (2a-Q1(a)): app/Sources/UI/, names only the frozen
// Engine value types (TorrentRow is UI-layer) and Foundation. NO engine
// change was needed or made: the containing folder derives from facts the
// app ALREADY has — `TorrentRow.savePath` (seeded at add time from the
// same `TorrentAddOptions.savePath` the engine receives, and kept fresh by
// the 1 s refresh pass from the frozen `TorrentStatus.savePath`), plus the
// row's metadata `name`.
//
// DECISIONS (contract — the user-eyeball residual is rendering only):
//
// 1. ENABLEMENT RULE — any-revealable-target, NOT Properties' exactly-one:
//    the action is enabled when at least one target row has a known save
//    path (`savePath != nil`). Rationale against the requirement's
//    wording: the requirement is singular ("an 'Open containing folder'")
//    but carries NO single-target constraint the way Properties does (its
//    window shows ONE torrent — that is WHY PropertiesEnablement is
//    exactly-one). Opening folders has no such limit: Finder is happy to
//    show one window per folder, exactly like the house's bulk Start/
//    Pause/Stop/Remove actions are selection-aware. The rule is ONE pure
//    derivation (`isEnabled`/`revealable` below) that BOTH entry points
//    bind — the house single-derivation discipline (cf.
//    RowPresentation.stopEnabled: UI surfaces must not drift). In
//    practice every production row carries a save path from the moment it
//    is appended (add/addMagnet/restoreLibrary all know it), so the rule
//    reads "enabled whenever there is a target" — the nil case exists for
//    rows constructed without one (tests; a hypothetical future row
//    source) and must never claim an action it cannot address.
//
// 2. CONTAINING-FOLDER SEMANTICS — the folder that actually holds the
//    torrent's files, resolved at INVOCATION time off disk:
//     - libtorrent v2.1.3 places a MULTI-FILE torrent's files under
//       `save_path/<torrent name>/` automatically (vendored source,
//       vendor/libtorrent/src/file_storage.cpp file_path(): the
//       `m_name` append branch — the bridge passes the user's chosen
//       folder through as `save_path` unmodified, LibTorrentEngine.swift).
//       So for those torrents the containing folder is the SUBFOLDER, and
//       qBittorrent/Transmission's "Open containing folder" opens it.
//     - A SINGLE-FILE torrent's file sits directly in `save_path`, so its
//       containing folder is `save_path` itself.
//     - The app cannot tell single- from multi-file from the frozen
//       `TorrentStatus` surface, so the resolution is a DISK CHECK, in
//       order: (a) `savePath/<name>` exists -> that subfolder (the
//       multi-file case, or any torrent that has one); (b) else
//       `savePath` exists -> the save path itself (the single-file case,
//       and the honest fallback for a multi-file torrent whose subfolder
//       libtorrent has not created yet — e.g. not started/allocated);
//       (c) else nil. An empty row name (metadata not fetched) skips (a)
//       — there is no subfolder name to look for yet.
//
// 3. MISSING-FOLDER HONESTY — `folderURL` returning nil (the folder was
//    removed/moved on disk since the download) is the caller's signal to
//    surface an error, never to claim success (TorrentListView's alert).
//    Enablement does NOT disk-check: the pure rule must stay pure and
//    cheap (a filesystem probe per selection change would churn the
//    toolbar), so the disk truth is consulted at invocation, where the
//    result can be reported honestly.
//
// 4. SF SYMBOL — "folder" (probe-verified on this host 2026-12-27 via
//    NSImage(systemSymbolName:), the StatusPill house pattern; the
//    OpenContainingFolderTests runtime probe keeps it pinned). The plain
//    folder glyph is the torrent-client convention for this action
//    (qBittorrent/Transmission) and reads unambiguously beside the
//    toolbar's existing plus / info.circle. The filled variant was
//    rejected: the toolbar's other icons are outline-weight.

import Foundation

/// The pure rule + folder resolution for "Open Containing Folder" (see the
/// file header for all four decisions — enablement, folder semantics,
/// missing-folder honesty, symbol).
enum OpenContainingFolder {

    /// The toolbar icon's SF Symbol name (decision 4). ONE constant: the
    /// view and the runtime-probe test read the same value, so the pinned
    /// name cannot drift from the rendered one.
    static let toolbarSymbolName = "folder"

    /// The rows the action can address: those with a known save path
    /// (decision 1's nil case). Order preserved (the bulk action's
    /// per-torrent effect stays deterministic, the same contract
    /// `TorrentListView.targetRows(for:)` documents).
    static func revealable(_ rows: [TorrentRow]) -> [TorrentRow] {
        rows.filter { $0.savePath != nil }
    }

    /// The enablement derivation (decision 1): at least one target row has
    /// a known save path. BOTH entry points bind this — the context menu
    /// over its selection-aware targets, the toolbar over the visible
    /// selection's rows — so they cannot drift.
    static func isEnabled(_ rows: [TorrentRow]) -> Bool {
        !revealable(rows).isEmpty
    }

    /// The folder to open for `row` (decision 2's ordered disk check), or
    /// nil when nothing on disk matches (decision 3 — the caller reports,
    /// never claims success).
    ///
    /// `fileExists` is the injected existence step (the GuiSaveFolderRule
    /// D6-discipline seam): production defaults to the real filesystem;
    /// unit tests drive the three branches with a stub, so no test ever
    /// depends on (or races with) the real disk.
    static func folderURL(
        for row: TorrentRow,
        fileExists: (URL) -> Bool = {
            FileManager.default.fileExists(atPath: $0.path)
        }
    ) -> URL? {
        guard let savePath = row.savePath else { return nil }
        // (a) The libtorrent multi-file subfolder — only nameable once
        // metadata has arrived (an empty name has no subfolder to look
        // for; decision 2).
        if !row.name.isEmpty {
            let subfolder = savePath.appendingPathComponent(row.name)
            if fileExists(subfolder) { return subfolder }
        }
        // (b) The save path itself — the single-file case and the honest
        // fallback while a multi-file subfolder does not exist yet.
        if fileExists(savePath) { return savePath }
        // (c) Neither exists: removed/moved on disk — decision 3.
        return nil
    }
}