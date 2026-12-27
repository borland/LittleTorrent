// LittleTorrent — app layer: "Open Containing Folder" — the pure rule +
// folder resolution behind BOTH entry points (the list's selection-aware
// context menu and the toolbar icon; TorrentListView.swift wires them,
// this file holds no platform call).
//
// Boundary discipline: app/Sources/UI/, names only the frozen Engine value
// types (TorrentRow is UI-layer) and Foundation. NO engine change was
// needed: the containing folder derives from facts the app ALREADY has —
// `TorrentRow.savePath` and the row's metadata `name`.
//
// 1. ENABLEMENT RULE — any-revealable-target, NOT Properties' exactly-one:
//    the action is enabled when at least one target row has a known save
//    path. Opening folders carries NO single-target constraint the way
//    Properties does (its window shows ONE torrent — that is WHY
//    PropertiesEnablement is exactly-one); Finder is happy to show one
//    window per folder, like the house's bulk Start/Pause/Stop/Remove
//    actions. ONE pure derivation (`isEnabled`/`revealable` below) that
//    BOTH entry points bind — UI surfaces must not drift. The nil case
//    exists for rows constructed without a save path (tests) and must
//    never claim an action it cannot address.
//
// 2. CONTAINING-FOLDER SEMANTICS — the folder that actually holds the
//    torrent's files, resolved at INVOCATION time off disk:
//     - libtorrent v2.1.3 places a MULTI-FILE torrent's files under
//       `save_path/<torrent name>/` automatically (vendored source,
//       vendor/libtorrent/src/file_storage.cpp file_path(): the `m_name`
//       append branch). For those torrents the containing folder is the
//       SUBFOLDER.
//     - A SINGLE-FILE torrent's file sits directly in `save_path`, so its
//       containing folder is `save_path` itself.
//     - The app cannot tell single- from multi-file from the frozen
//       `TorrentStatus` surface, so the resolution is a DISK CHECK, in
//       order: (a) `savePath/<name>` exists -> that subfolder; (b) else
//       `savePath` exists -> the save path itself (the single-file case,
//       and the honest fallback for a multi-file torrent whose subfolder
//       libtorrent has not created yet — e.g. not started/allocated);
//       (c) else nil. An empty row name (metadata not fetched) skips (a)
//       — there is no subfolder name to look for yet.
//
// 3. MISSING-FOLDER HONESTY — `folderURL` returning nil (the folder was
//    removed/moved on disk since the download) is the caller's signal to
//    surface an error, never to claim success. Enablement does NOT
//    disk-check: the pure rule must stay pure and cheap (a filesystem
//    probe per selection change would churn the toolbar), so the disk
//    truth is consulted at invocation, where the result can be reported
//    honestly.
//
// 4. SF SYMBOL — "folder": the torrent-client convention for this action,
//    reading unambiguously beside the toolbar's plus / info.circle. The
//    filled variant was rejected: the toolbar's other icons are
//    outline-weight.

import Foundation

/// The pure rule + folder resolution for "Open Containing Folder" (see the
/// file header for all four decisions — enablement, folder semantics,
/// missing-folder honesty, symbol).
enum OpenContainingFolder {

    /// The toolbar icon's SF Symbol name. ONE constant, so the name cannot
    /// drift from the rendered one.
    static let toolbarSymbolName = "folder"

    /// The rows the action can address: those with a known save path.
    /// Order preserved — the bulk action's per-torrent effect stays
    /// deterministic.
    static func revealable(_ rows: [TorrentRow]) -> [TorrentRow] {
        rows.filter { $0.savePath != nil }
    }

    /// The enablement derivation: at least one target row has a known save
    /// path. BOTH entry points bind this — the context menu and the
    /// toolbar — so they cannot drift.
    static func isEnabled(_ rows: [TorrentRow]) -> Bool {
        !revealable(rows).isEmpty
    }

    /// The folder to open for `row` (the ordered disk check), or nil when
    /// nothing on disk matches — the caller reports, never claims success.
    ///
    /// `fileExists` is the injected existence step: production defaults to
    /// the real filesystem; unit tests drive the three branches with a
    /// stub, so no test ever depends on (or races with) the real disk.
    static func folderURL(
        for row: TorrentRow,
        fileExists: (URL) -> Bool = {
            FileManager.default.fileExists(atPath: $0.path)
        }
    ) -> URL? {
        guard let savePath = row.savePath else { return nil }
        // (a) The libtorrent multi-file subfolder — only nameable once
        // metadata has arrived (an empty name has no subfolder to look
        // for).
        if !row.name.isEmpty {
            let subfolder = savePath.appendingPathComponent(row.name)
            if fileExists(subfolder) { return subfolder }
        }
        // (b) The save path itself — the single-file case and the honest
        // fallback while a multi-file subfolder does not exist yet.
        if fileExists(savePath) { return savePath }
        // (c) Neither exists: removed/moved on disk.
        return nil
    }
}