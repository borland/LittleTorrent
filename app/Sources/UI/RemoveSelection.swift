// LittleTorrent — app layer: the toolbar Remove button's PURE
// derivation — ONE button that removes the selected torrents from the
// app, deciding PER TORRENT whether its files are kept or deleted.
//
// Boundary discipline: app/Sources/UI/, names only the frozen Engine value
// types (TorrentRow is UI-layer) and Foundation. NO platform call lives
// here — TorrentListView.swift wires the button (icon, tooltip, action).
//
// 1. THE FILE-HANDLING RULE — CONSERVATIVE BY CONSTRUCTION: a row's files
//    are deleted ONLY when the derivation can POSITIVELY PROVE the data on
//    disk is incomplete; every row it cannot prove partial keeps its files.
//    This button destroys user data, so the safe side of every ambiguity is
//    KEEP — keeping a partial download the user wanted gone is a missed
//    cleanup (the context menu's Remove & Delete Files still covers it),
//    while deleting a complete download is unrecoverable.
//
//    WHY COMPLETENESS CANNOT BE A STATE-EQUALITY TEST (the shape of this
//    file's earlier draft, and why the predicate below is what it is):
//    `LibTorrentTorrent.mapStatus` derives a row's state as
//    `raw.paused ? (raw.autoManaged ? .queued : .paused) : mapStateRaw(raw.stateRaw)`
//    — the PAUSED FLAG WINS over `state_t`. So a COMPLETE torrent the user
//    has paused, or one libtorrent holds in its queue (paused + auto-managed),
//    reads `.paused` / `.queued`, NEVER `.seeding`, however much data it has.
//    A rule of "`.seeding` keeps, everything else deletes" therefore deleted
//    the files of complete paused torrents — the exact loss this button must
//    not have. The engine's own rename pass documents the same fact from the
//    other side: `PartFileNaming.isComplete`'s doc records that "`stateRaw`
//    is state-derived and independent of the paused flag, so a PAUSED seeded
//    torrent still reads complete". The UI layer cannot see `stateRaw`, so
//    no equality test on `TorrentRow.state` can express completeness.
//
//    Per selected row, the removal's file handling:
//     - KNOWN-INCOMPLETE -> DELETE. The observed state is one where
//       libtorrent's own `state_t` says the wanted data is not all present
//       (`.downloading` = wanted pieces missing, `.fetchingMetadata` = no
//       metadata yet, `.allocating` = space being reserved), OR the state is
//       a HOLD whose underlying `state_t` the paused flag discarded
//       (`.paused`, `.queued`) and the row's `progress < 1.0` settles it.
//       Progress is used HERE only as a sufficient INCOMPLETENESS proof,
//       never as a completeness one: `progress < 1.0` means wanted bytes are
//       missing, while `progress == 1.0` does NOT mean complete (libtorrent
//       counts only WANTED pieces, so a torrent with deselected files reads
//       1.0 while files are still absent — the reason
//       `PartFileNaming.isComplete` is state-based, and the reason no KEEP
//       below leans on progress).
//     - EVERYTHING ELSE -> KEEP:
//        - `.seeding` — complete; the rename pass's own verdict (it has
//          already stripped the ".part" names at that state).
//        - `.stopped` — no engine presence: `deleteFiles: true` CANNOT
//          delete a stopped row's files (TorrentListViewModel.remove's
//          documented limitation — enumerating them needs the metadata Stop
//          released). Routing stopped rows to the delete side would make the
//          button claim a deletion that cannot happen.
//        - `.checking`, `.checkingResumeData` — a RE-CHECK OF COMPLETE DATA
//          reports these (resume data is verified before a finished torrent
//          seeds again), and their progress is the CHECK's own progress, not
//          a settled fact about what is on disk. Neither fact supports a
//          deletion, so both keep.
//        - `.moving` — a move can carry complete data.
//        - NIL STATE (never observed by a refresh pass) — the nil-state
//          honesty rule the whole app derives from (RowPresentation.swift:
//          "a `nil` state ... means no enablement — NOT 'paused', NOT
//          'active'"; StartStopToggle.swift: "an unknown state claims no
//          action"). An unobserved row has NOT been observed incomplete, and
//          incompleteness is what licenses a deletion. This also closes the
//          window the earlier draft left open: a COMPLETE torrent restarted
//          from Stopped is re-added with `progress: 0.0, state: nil`
//          (`appendRow`) until the first poll tick, and deleting inside that
//          window destroyed complete files. Now the window keeps.
//     Accepted cost of the conservatism, stated plainly: a PARTIAL torrent
//     removed while paused-and-not-yet-observed keeps its ".part" files (the
//     nil window, and `.stopped`, which cannot be deleted through at all).
//     The honest recovery is the one the view model already documents — the
//     context menu's Remove & Delete Files.
//
// 2. PARTITION, NOT A PER-ROW ACTION — the view model's bulk
//    `remove(ids:deleteFiles:)` takes ONE flag for the whole id list, so
//    the derivation partitions the selection into (keepFiles, deleteFiles)
//    id lists and the view makes two bulk calls. The ORDER is
//    load-bearing and lives in the view: keep-files FIRST, delete-files
//    second — the bulk contract is fail-fast, so a failure in the keep
//    pass aborts before any file deletion is attempted. Order preserved
//    within each side (the bulk loop's per-torrent effects stay
//    deterministic).
//
// 3. ENABLEMENT — every row is removable in every state (the view model
//    drops the row; only the engine call is state-sensitive, and a
//    non-stopped row has engine membership by construction), so the
//    button is enabled on a NON-EMPTY selection — nothing state-gated.
//    The view applies it to the VISIBLE selection (the
//    never-address-a-filter-hidden-torrent discipline the Reveal and
//    Start/Stop toolbar buttons share).
//
// 4. TITLES + SYMBOL — "Remove": the same word the context menu's
//    removal item uses, so the toolbar and the menu cannot drift in
//    naming. The tooltip carries the CONDITIONAL file handling in full —
//    a bare "Remove" would hide the destructive half of the button.
//    "trash": the deletion convention, outline weight to match the
//    toolbar's other icons (plus, folder, info.circle — the same
//    rationale RevealInFinder recorded when it rejected filled
//    variants).

import Foundation

/// The pure derivation for the toolbar Remove button (see the file header
/// for the rule, the partition, enablement, and symbols). Static,
/// side-effect-free, deterministic — unit-testable without a window or an
/// engine.
enum RemoveSelection {

    /// The action's name — the same word the context menu's removal item
    /// uses. ONE constant, so the surfaces cannot drift.
    static let actionTitle = "Remove"

    /// The toolbar tooltip's full sentence: the conditional file handling
    /// is the button's whole meaning, and a bare "Remove" would hide the
    /// destructive half. Wording is pinned to the rule above — it promises
    /// deletion ONLY for torrents known to be incomplete, and says so for
    /// the complete, stopped, and unobserved rows that keep their files.
    static let helpDetail =
        "Remove the selected torrents from the app — downloads known to "
        + "be incomplete have their partial (.part) files deleted; "
        + "complete, stopped, or not-yet-observed torrents keep theirs."

    /// The toolbar icon's SF Symbol name. ONE constant, so the name cannot
    /// drift from the rendered one.
    static let toolbarSymbolName = "trash"

    /// Whether the row's data is PROVEN incomplete — the only reading that
    /// licenses a deletion (see the file header). A nil state proves
    /// nothing; `.seeding` proves complete; the verification and move states
    /// can hold complete data; the holds (`.paused`, `.queued`) are settled
    /// by the row's own progress.
    static func isKnownIncomplete(_ row: TorrentRow) -> Bool {
        guard let state = row.state else { return false }
        switch state {
        case .downloading, .fetchingMetadata, .allocating:
            // libtorrent's own state_t: wanted data not all present.
            return true
        case .paused, .queued:
            // The paused flag discarded the underlying state_t
            // (mapStatus), so the row's progress is the settled fact:
            // wanted bytes missing => partial. A COMPLETE paused/queued
            // torrent reads progress 1.0 and keeps.
            return row.progress < 1.0
        case .seeding, .stopped, .checking, .checkingResumeData, .moving:
            // Complete by verdict, undeletable, or possibly complete —
            // never a deletion.
            return false
        }
    }

    /// The partition: the selection's ids split into the rows whose files
    /// are KEPT (everything the derivation cannot prove partial — complete,
    /// stopped, held-complete, and unobserved) and the rows whose files are
    /// DELETED (the proven-incomplete). Order preserved within each side.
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

    /// The enablement derivation: a non-empty selection. Every row is
    /// removable in every state (nothing is state-gated — see the file
    /// header); an empty selection addresses nothing.
    static func isEnabled(_ rows: [TorrentRow]) -> Bool {
        !rows.isEmpty
    }
}