import Foundation

// LittleTorrent — ".part" partial-file naming (Enhancement, 2026-12-27).
//
// THE INVESTIGATION (why this feature exists as CLIENT-side logic):
// libtorrent v2.1.3 has NO built-in incomplete-file naming. Every ".part"
// hit in the vendored tree (src/part_file.cpp, src/posix_part_file.cpp,
// add_torrent_params.part_file_dir) is the PIECE-level part file — the
// block-sized scratch file libtorrent writes incomplete pieces into while
// downloading — not a file-level naming convention. qBittorrent's "!qB"
// suffix and Transmission's "rename-partial-files" are CLIENT-side
// conventions built on the same primitive this file uses:
// `torrent_handle::rename_file` (torrent_handle.hpp:1422), which:
//   - works at ANY torrent state — `torrent::rename_file` (torrent.cpp:9423)
//     gates only on session shutdown, never on downloading/checking/seeding;
//   - completes asynchronously via file_renamed_alert / file_rename_failed_alert
//     (torrent.cpp:5631 on_file_renamed);
//   - succeeds even when the file does not exist yet — the recorded name then
//     applies to the file libtorrent will CREATE (storage_utils.cpp:367-378,
//     "just succeed and change the filename that will be created"), which is
//     what makes the magnet case work: the rename lands after metadata and
//     BEFORE the first byte is written, so a half-completed file is never
//     briefly visible under its final name;
//   - refuses to overwrite an existing target (file_exists error,
//     storage_utils.cpp:397-404) — collisions fail loudly instead of
//     silently destroying a file;
//   - persists through resume data: write_resume_data.cpp:204-214 exports
//     the renames ("mapped_files"), read_resume_data.cpp:303-312 restores
//     them, torrent.cpp:2050 imports them at add, and the hash-check paths
//     resolve file names THROUGH the rename layer (torrent.cpp:2171/2185,
//     pread_storage.cpp:372 verify_resume over names()) — so a ".part" file
//     on disk still matches its resume data across restarts.
// So this is branch 3 of the requirement's decision tree: implement the
// ".part" convention client-side on top of the rename primitive.
//
// THE NAMING RULE (per file, every file):
// The suffix is appended AFTER the extension — "file.mkv" -> "file.mkv.part",
// "dir/notes.txt" -> "dir/notes.txt.part" (directory components are kept;
// only the leaf is suffixed). Trailing ".part" rather than an inserted
// ".part." because macOS resolves a file's type by its FINAL extension:
// "file.part.mkv" would still be typed as an MKV movie and QuickLook/Finder
// would offer to OPEN the half-downloaded file (exactly what the requirement
// forbids), while ".part" is not a document type macOS recognises, so the OS
// cannot present the incomplete file as playable/viewable media.
//
// NATIVE-PART FILES: a torrent file whose ORIGINAL name already ends in
// ".part" is left completely alone — it is natively partial, the requirement
// is already satisfied by its name, and touching it would risk corrupting
// its identity (see the plan's skip rules below).
//
// THIS FILE IS PURE LOGIC — no engine, no Foundation beyond String/Bool.
// LibTorrentEngine drives it from the alert loop; the unit tests
// (app/Tests/PartFileNamingTests.swift) pin every rule here.

/// The ".part" naming rule and completion predicate, as pure functions.
enum PartFileNaming {

    /// The suffix appended to (and removed from) incomplete files.
    static let suffix = ".part"

    /// The incomplete-file name for one torrent-relative path: the suffix is
    /// appended to the LEAF component, keeping any directory components
    /// ("dir/file.mkv" -> "dir/file.mkv.part"). Torrent paths use '/' as the
    /// separator (libtorrent's file_storage contract), so splitting on '/' —
    /// not on the platform separator — is the correct decomposition.
    static func partialName(forPath path: String) -> String {
        if let slash = path.lastIndex(of: "/") {
            return path.prefix(upTo: slash) + "/" + partialName(forLeaf: String(path[path.index(after: slash)...]))
        }
        return partialName(forLeaf: path)
    }

    private static func partialName(forLeaf leaf: String) -> String {
        leaf + suffix
    }

    /// Whether the torrent is COMPLETE (all wanted data present) — the point
    /// at which ".part" names are renamed back to the torrent's canonical
    /// names. The predicate is the libtorrent `torrent_status::state_t`
    /// numeric set {finished = 4, seeding = 5} — the same raw values
    /// `LTStatus.stateRaw` carries (the bridge exposes the raw numeric; this
    /// is the Swift-side interpretation). `stateRaw` is state-derived and
    /// independent of the paused flag, so a PAUSED seeded torrent still reads
    /// complete (a resumed-then-paused seed must not carry ".part" names).
    ///
    /// Deliberately NOT `progress == 1.0`: libtorrent's progress counts only
    /// WANTED pieces (total_wanted_done / total_wanted, torrent.cpp:12875,
    /// with total_wanted over the picker's want(), torrent.cpp:4526), so a
    /// torrent with deselected files reaches progress 1.0 while still
    /// incomplete on disk — progress alone cannot express the choice; the
    /// state set makes it explicit.
    ///
    /// KNOWN RESIDUAL of the {4, 5} choice: `finished = 4` means "download
    /// finished but some pieces are filtered and won't get downloaded"
    /// (torrent_status.hpp:84-87; torrent::finished(), torrent.cpp:9120,
    /// "all interesting pieces have been downloaded"). So a torrent that
    /// reaches state 4 with files still deselected is complete HERE, and the
    /// plan strips ".part" from ALL of its files — including the
    /// never-downloaded ones. That is harmless on disk for files that were
    /// never written (libtorrent creates files on first write, and
    /// initialize_storage's zero-size creation skips priority-0 files,
    /// storage_utils.cpp:700-705/733 — there is no file to misname), but
    /// a file that was PARTIALLY downloaded before being deselected does
    /// lose its ".part" suffix at state 4, sitting under its canonical name
    /// with partial data. Deselection is not exposed by the UI or the
    /// scripting layer — only by the engine API — and re-selecting a file
    /// returns the torrent to downloading(3), where the next pass re-applies
    /// ".part" (the plan's apply rule keys on current != expected).
    static func isComplete(stateRaw: Int) -> Bool {
        stateRaw == 4 || stateRaw == 5
    }

    /// The renames to apply now, as (file index, new torrent-relative path)
    /// pairs. Pure and IDEMPOTENT: feeding this function the state its own
    /// output produced yields an EMPTY plan (renaming an already-renamed name
    /// is a no-op — the plan simply does not contain it again).
    ///
    /// - Parameters:
    ///   - originalNames: each file's canonical path as the .torrent declares
    ///     it (the bridge's `LTFile.name`).
    ///   - currentNames: each file's CURRENT path with renames applied (the
    ///     bridge's `LTFile.currentName`), parallel to `originalNames`.
    ///   - complete: `isComplete(stateRaw:)` for the torrent.
    ///
    /// Rules (all per file, by index):
    ///  - Mismatched array lengths -> empty plan (defensive; the bridge
    ///    guarantees parallel arrays, but a plan built from disagreeing
    ///    inputs must not rename anything).
    ///  - Original name already ends in ".part" (natively partial) -> never
    ///    touched in EITHER direction: not suffixed again (that would create
    ///    "x.part.part"), and never stripped at completion (that would
    ///    corrupt a complete file whose canonical name legitimately ends in
    ///    ".part" — stripping is keyed on the name WE created, below).
    ///  - Incomplete and current != expected(".part" name) -> rename to the
    ///    expected name. This is also the FAILURE-RETRY path: a rename that
    ///    failed earlier (file moved/locked/permission) left the current name
    ///    unrenamed, so the next trigger re-plans it. The trigger is any
    ///    alert for the torrent EXCEPT the rename-failure alert itself
    ///    (LibTorrentEngine.drainAlerts excludes file_rename_failed from the
    ///    touched set), so a persistently failing rename is re-planned once
    ///    per external trigger and never re-attempts on its own failure.
    ///  - Complete and current == expected (a name this rule created) ->
    ///    rename back to the original. Keying the strip on the EXPECTED name
    ///    (not merely "ends in .part") is what makes natively-partial files
    ///    and foreign renames safe.
    ///  - Otherwise -> no rename (already in the desired state; idempotence).
    static func plan(originalNames: [String],
                     currentNames: [String],
                     complete: Bool) -> [(index: Int, newName: String)] {
        guard originalNames.count == currentNames.count else { return [] }
        var renames: [(index: Int, newName: String)] = []
        renames.reserveCapacity(originalNames.count)
        for (index, original) in originalNames.enumerated() {
            // Natively partial: the name already says ".part"; leave it be.
            if original.hasSuffix(suffix) { continue }
            let expected = partialName(forPath: original)
            let current = currentNames[index]
            if !complete {
                if current != expected {
                    renames.append((index, expected))
                }
            } else if current == expected {
                renames.append((index, original))
            }
        }
        return renames
    }
}