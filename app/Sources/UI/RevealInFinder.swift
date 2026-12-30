// LittleTorrent — app layer: "Reveal in Finder" — the pure rule + target
// resolution behind BOTH entry points (the list's selection-aware context
// menu and the toolbar icon; TorrentListView.swift wires them, this file
// holds no platform call).
//
// Boundary discipline: app/Sources/UI/, names only the frozen Engine value
// types (TorrentRow is UI-layer) and Foundation. NO engine change is
// needed: the reveal target derives from facts the app ALREADY has —
// `TorrentRow.savePath` and the row's metadata `name`.
//
// 1. ENABLEMENT RULE — any-revealable-target, NOT Properties' exactly-one:
//    the action is enabled when at least one target row has a known save
//    path. Revealing carries NO single-target constraint the way Properties
//    does (its window shows ONE torrent — that is WHY
//    PropertiesEnablement is exactly-one); Finder is happy to select many
//    items in ONE window, like the house's bulk Start/Pause/Stop/Remove
//    actions. ONE pure derivation (`isEnabled`/`revealable` below) that
//    BOTH entry points bind — UI surfaces must not drift. The nil case
//    exists for rows constructed without a save path (tests) and must
//    never claim an action it cannot address.
//
// 2. TARGET SEMANTICS — the torrent's item(s) ON DISK, selected in Finder
//    (Finder's own Reveal semantics), resolved at INVOCATION time off disk:
//     - libtorrent v2.1.3 places a MULTI-FILE torrent's files under
//       `save_path/<torrent name>/` automatically (vendored source,
//       vendor/libtorrent/src/file_storage.cpp file_path(): the `m_name`
//       append branch). For those torrents the target is the SUBFOLDER.
//     - A SINGLE-FILE torrent's file sits directly in `save_path`, so the
//       target is the FILE itself — selecting it is the correct reveal
//       (and must never OPEN it: launching the file's own app is why
//       `activateFileViewerSelecting`, not `open(_:)`, is the action).
//     - The app cannot tell single- from multi-file from the frozen
//       `TorrentStatus` surface, so the resolution is a DISK CHECK, in
//       order: (a) `savePath/<name>` exists -> that item (file OR folder —
//       no isDirectory distinction is needed; whatever exists there IS
//       the torrent's on-disk item); (b) else `savePath/<name>.part`
//       exists -> that item; (c) else `savePath` exists -> the save path
//       itself (the honest fallback for a multi-file torrent whose
//       subfolder libtorrent has not created yet — e.g. not
//       started/allocated); (d) else nil. An empty row name (metadata not
//       fetched) skips (a) and (b) — there is no item name to look for
//       yet.
//     - MID-DOWNLOAD single-file torrents carry ".part" on-disk names
//       (PartFileNaming renames the FILE, the row's metadata name stays
//       canonical), so branch (a) misses and (b) queries the ".part"
//       name — SELECTING the partial file itself, not merely opening the
//       folder that contains it. The suffix comes from PartFileNaming so
//       the two cannot drift.
//
// 3. MISSING-ITEM HONESTY — an unresolvable row (file removed/moved on
//    disk since the download) is collected and reported by the caller,
//    never glossed over. `activateFileViewerSelecting` returns VOID —
//    there is NO observable success signal from the platform call — so the
//    contract only ever reports what it KNOWS (unresolved rows); it never
//    claims success the call cannot confirm. Enablement does NOT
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

/// The pure rule + target resolution for "Reveal in Finder" (see the file
/// header for all four decisions — enablement, target semantics,
/// missing-item honesty, symbol).
enum RevealInFinder {

    /// The toolbar icon's SF Symbol name. ONE constant, so the name cannot
    /// drift from the rendered one.
    static let toolbarSymbolName = "folder"

    /// The action's name on EVERY user-facing surface (context-menu title,
    /// toolbar tooltip, accessibility label). ONE constant, so the surfaces
    /// cannot drift.
    static let actionTitle = "Reveal in Finder"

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

    /// The disk item to SELECT for `row` (the ordered disk check), or nil
    /// when nothing on disk matches — the caller reports, never claims
    /// success. The item is the torrent's FILE (single-file) or FOLDER
    /// (multi-file subfolder); which one exists is decided by disk, not
    /// by guessing.
    ///
    /// `fileExists` is the injected existence step: production defaults to
    /// the real filesystem; unit tests drive every branch with a stub,
    /// so no test ever depends on (or races with) the real disk.
    static func targetURL(
        for row: TorrentRow,
        fileExists: (URL) -> Bool = {
            FileManager.default.fileExists(atPath: $0.path)
        }
    ) -> URL? {
        guard let savePath = row.savePath else { return nil }
        // (a) The libtorrent on-disk item — only nameable once metadata
        // has arrived (an empty name has nothing to look for). A FILE
        // here is a correct target: selecting it is the reveal.
        if !row.name.isEmpty {
            let named = savePath.appendingPathComponent(row.name)
            if fileExists(named) { return named }
            // (b) The mid-download ".part" name — PartFileNaming holds
            // the rule, so the suffix cannot drift from the rename pass.
            // A natively-partial name (already ending ".part") yields a
            // double-suffixed miss; branch (a) covers that file under
            // its own name. Selecting the partial FILE beats revealing
            // only the folder that contains it.
            let partial = savePath.appendingPathComponent(
                PartFileNaming.partialName(forPath: row.name))
            if fileExists(partial) { return partial }
        }
        // (c) The save path itself — the honest fallback while a
        // multi-file subfolder libtorrent has not created yet (nothing
        // written to disk at all); the item is inside it.
        if fileExists(savePath) { return savePath }
        // (d) None of the above exists: removed/moved on disk.
        return nil
    }

    /// Resolves every row's target and hands the FULL resolved set to
    /// `select` in ONE call — one Finder window with everything selected,
    /// the item(s) on disk. Resolved paths are DEDUPED (order
    /// preserved), so several single-file torrents sharing a save folder
    /// select it once. Returns the display names of rows with nothing on
    /// disk — the caller's report material.
    ///
    /// `select` is the injection seam: production passes the real
    /// `NSWorkspace.shared.activateFileViewerSelecting`; unit tests record
    /// the (urls, call count) instead — no test ever touches Finder.
    /// `fileExists` is the same injected existence step as `targetURL`.
    static func reveal(
        _ rows: [TorrentRow],
        fileExists: (URL) -> Bool = {
            FileManager.default.fileExists(atPath: $0.path)
        },
        select: ([URL]) -> Void
    ) -> [String] {
        var urls: [URL] = []
        var seenPaths = Set<String>()
        var missing: [String] = []
        for row in rows {
            guard let url = targetURL(for: row, fileExists: fileExists) else {
                // Nothing on disk matches — report, never claim success.
                missing.append(row.displayName)
                continue
            }
            // Dedup: a shared folder selects once, however many selected
            // torrents resolve to it.
            guard !seenPaths.contains(url.path) else { continue }
            seenPaths.insert(url.path)
            urls.append(url)
        }
        // One call, only when there is something to select — an empty
        // selection would ask Finder for a window with nothing in it.
        if !urls.isEmpty { select(urls) }
        return missing
    }

    /// The action alert's message for unresolved rows — names the feature
    /// AND the cause, and claims nothing about what Finder did (the call
    /// itself has no observable result).
    static func missingItemsMessage(_ names: [String]) -> String {
        "Could not reveal in Finder — nothing on disk for: "
            + names.joined(separator: ", ")
    }
}