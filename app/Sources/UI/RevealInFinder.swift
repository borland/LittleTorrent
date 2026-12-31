// LittleTorrent — app layer: "Reveal in Finder" — the pure rule + target
// resolution behind both entry points (context menu and toolbar icon;
// TorrentListView.swift wires them, this file holds no platform call).
// UI code here must never name a bridge type.
//
// Enablement is any-revealable-target, NOT Properties' exactly-one:
// Finder selects many items in one window. Both entry points bind the
// same pure derivation so they cannot drift.
//
// Target semantics: libtorrent v2.1.3 places a MULTI-FILE torrent's files
// under `save_path/<torrent name>/`, while a SINGLE-FILE torrent's file
// sits directly in `save_path`. The app cannot tell the two from the
// frozen `TorrentStatus` surface, so the target is resolved by an ordered
// disk check at invocation time (not at enablement — a filesystem probe
// per selection change would churn the toolbar). The reveal must SELECT,
// never OPEN: `activateFileViewerSelecting`, not `open(_:)`.
//
// Missing-item honesty: `activateFileViewerSelecting` returns void — no
// observable success signal — so the contract only reports what it knows
// (unresolved rows) and never claims success the call cannot confirm.

import Foundation

enum RevealInFinder {

    static let toolbarSymbolName = "folder"

    /// The one constant every user-facing surface uses, so the surfaces
    /// cannot drift.
    static let actionTitle = "Reveal in Finder"

    /// Order preserved — the bulk action's per-torrent effect stays
    /// deterministic.
    static func revealable(_ rows: [TorrentRow]) -> [TorrentRow] {
        rows.filter { $0.savePath != nil }
    }

    static func isEnabled(_ rows: [TorrentRow]) -> Bool {
        !revealable(rows).isEmpty
    }

    /// The disk item to select, or nil when nothing on disk matches —
    /// the caller reports, never claims success.
    ///
    /// `fileExists` is the injected existence step (test seam): tests
    /// drive every branch with a stub and never race with the real disk.
    static func targetURL(
        for row: TorrentRow,
        fileExists: (URL) -> Bool = {
            FileManager.default.fileExists(atPath: $0.path)
        }
    ) -> URL? {
        guard let savePath = row.savePath else { return nil }
        // Only nameable once metadata has arrived — an empty name has
        // nothing to look for.
        if !row.name.isEmpty {
            let named = savePath.appendingPathComponent(row.name)
            if fileExists(named) { return named }
            // Mid-download ".part" name; PartFileNaming holds the rule
            // so the suffix cannot drift from the rename pass. Selecting
            // the partial file beats revealing only its folder.
            let partial = savePath.appendingPathComponent(
                PartFileNaming.partialName(forPath: row.name))
            if fileExists(partial) { return partial }
        }
        // Honest fallback while a multi-file subfolder libtorrent has not
        // created yet; the item is inside it.
        if fileExists(savePath) { return savePath }
        return nil
    }

    /// Resolves every row's target and hands the resolved set to
    /// `select` in ONE call — one Finder window, everything selected.
    /// Paths are deduped (order preserved). Returns the display names of
    /// rows with nothing on disk — the caller's report material.
    ///
    /// `select` is the injection seam: tests record (urls, call count)
    /// instead — no test ever touches Finder.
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
                missing.append(row.displayName)
                continue
            }
            // A shared folder selects once, however many torrents
            // resolve to it.
            guard !seenPaths.contains(url.path) else { continue }
            seenPaths.insert(url.path)
            urls.append(url)
        }
        // An empty selection would ask Finder for a window with nothing
        // in it.
        if !urls.isEmpty { select(urls) }
        return missing
    }

    /// Names the feature and the cause; claims nothing about what Finder
    /// did (the call has no observable result).
    static func missingItemsMessage(_ names: [String]) -> String {
        "Could not reveal in Finder — nothing on disk for: "
            + names.joined(separator: ", ")
    }
}