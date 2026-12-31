// LittleTorrent — app layer: the remove action's pure derivation — one
// entry point (toolbar button and backspace/delete key) that removes the
// selected torrents after a confirmation, deciding per torrent whether
// its files are kept or deleted. TorrentListView.swift wires the button.
//
// The file-handling rule is conservative by construction: a row's files
// are deleted ONLY when the derivation can positively prove the data on
// disk is incomplete; every row it cannot prove partial keeps its files.
// Deleting a complete download is unrecoverable; keeping a partial one is
// a missed cleanup the context menu's Remove & Delete Files still covers.
//
// Why completeness cannot be a state-equality test: libtorrent's paused
// flag WINS over `state_t` in `LibTorrentTorrent.mapStatus`, so a complete
// paused/queued torrent reads `.paused`/`.queued`, never `.seeding`.
// Progress is used only as a sufficient INCOMPLETENESS proof, never a
// completeness one: `progress == 1.0` does not mean complete (libtorrent
// counts only WANTED pieces, so deselected files read 1.0 while files are
// absent). Stopped rows keep: `deleteFiles: true` cannot delete a stopped
// row's files (the metadata Stop released). Unobserved (nil) rows keep:
// a complete torrent re-added from Stopped reads `progress: 0.0,
// state: nil` until the first poll, and deleting in that window would
// destroy complete files.
//
// The view model's bulk `remove(ids:deleteFiles:)` takes one flag for the
// whole id list, so the derivation partitions the selection into
// (keepFiles, deleteFiles). The ORDER is load-bearing and lives in the
// view: keep-files FIRST — the bulk contract is fail-fast, so a failure
// in the keep pass aborts before any deletion is attempted.
//
// Enablement: a non-empty selection; nothing is state-gated.
//
// The confirmation sheet's checkbox gates deletion for the whole
// selection while the partition decides per row; the two compose by
// subordination, never override — checking it never widens the deletion
// beyond the partition's delete side. The checkbox default
// (`defaultDeleteFiles`) uses the same reading that fills the delete
// side, so default and gate cannot disagree.

import Foundation

enum RemoveSelection {

    /// The same word the context menu's removal item uses, so the
    /// surfaces cannot drift.
    static let actionTitle = "Remove"

    /// The tooltip carries the conditional file handling in full — a bare
    /// "Remove" would hide the destructive half.
    static let helpDetail =
        "Remove the selected torrents from the app — downloads known to "
        + "be incomplete have their partial (.part) files deleted; "
        + "complete, stopped, or not-yet-observed torrents keep theirs."

    static let toolbarSymbolName = "trash"

    /// Scoped to what checking it actually deletes, so the dialog never
    /// promises a deletion of complete, stopped, or unobserved torrents'
    /// files.
    static let deleteFilesCheckboxLabel =
        "Also delete the files of downloads known to be incomplete"

    /// States the one deletion that can never be performed (a stopped
    /// row's files), so the dialog does not let the checkbox imply it.
    static let stoppedFilesNote =
        "Stopped torrents keep their files — deleting them needs the "
        + "engine's metadata, which Stop releases."

    /// Proven-incomplete is the only reading that licenses a deletion.
    /// A nil state proves nothing; the verification and move states can
    /// hold complete data; the holds are settled by the row's progress.
    static func isKnownIncomplete(_ row: TorrentRow) -> Bool {
        guard let state = row.state else { return false }
        switch state {
        case .downloading, .fetchingMetadata, .allocating:
            return true
        case .paused, .queued:
            // The paused flag discarded the underlying state_t, so
            // progress is the settled fact. A complete paused/queued
            // torrent reads progress 1.0 and keeps.
            return row.progress < 1.0
        case .seeding, .stopped, .checking, .checkingResumeData, .moving:
            return false
        }
    }

    /// Order preserved within each side.
    static func partition(
        _ rows: [TorrentRow]
    ) -> (keepFiles: [TorrentID], deleteFiles: [TorrentID]) {
        var keepFiles: [TorrentID] = []
        var deleteFiles: [TorrentID] = []
        for row in rows {
            if isKnownIncomplete(row) {
                deleteFiles.append(row.id)
            } else {
                keepFiles.append(row.id)
            }
        }
        return (keepFiles, deleteFiles)
    }

    /// ON exactly when the selection contains a proven-incomplete row —
    /// the same reading that fills the partition's delete side, so the
    /// default and the deletion it gates cannot disagree. An all-complete,
    /// all-stopped, all-unobserved, or empty selection seeds OFF.
    static func defaultDeleteFiles(_ rows: [TorrentRow]) -> Bool {
        rows.contains(where: isKnownIncomplete)
    }

    static func isEnabled(_ rows: [TorrentRow]) -> Bool {
        !rows.isEmpty
    }
}