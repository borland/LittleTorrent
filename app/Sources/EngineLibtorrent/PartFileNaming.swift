import Foundation

// LittleTorrent — ".part" partial-file naming.
//
// libtorrent has NO built-in incomplete-file naming — every ".part" in the
// vendored tree (src/part_file.cpp and friends) is the PIECE-level scratch
// file libtorrent writes incomplete pieces into, not a naming convention.
// qBittorrent's "!qB" suffix and Transmission's "rename-partial-files" are
// client-side conventions built on `torrent_handle::rename_file`
// (torrent_handle.hpp:1422), which:
//   - works at ANY torrent state — torrent.cpp:9423 gates only on session
//     shutdown, never on downloading/checking/seeding;
//   - completes asynchronously via file_renamed_alert / file_rename_failed_alert;
//   - succeeds even when the file does not exist yet — the recorded name then
//     applies to the file libtorrent will CREATE (storage_utils.cpp:367-378),
//     so a magnet's rename lands after metadata and before the first byte is
//     written, and a half-completed file is never briefly visible under its
//     final name;
//   - refuses to overwrite an existing target (file_exists error,
//     storage_utils.cpp:397-404) — collisions fail loudly instead of
//     silently destroying a file;
//   - persists through resume data: renames are exported as "mapped_files"
//     (write_resume_data.cpp:204-214) and restored at add (torrent.cpp:2050),
//     and the hash-check paths resolve names THROUGH the rename layer, so a
//     ".part" file on disk still matches its resume data across restarts.
//
// NAMING RULE (per file): the suffix goes AFTER the extension —
// "file.mkv" -> "file.mkv.part"; directory components are kept, only the
// leaf is suffixed. Trailing ".part" rather than an inserted ".part."
// because macOS resolves a file's type by its FINAL extension:
// "file.part.mkv" would still be typed as a movie and Finder/QuickLook
// would offer to OPEN the half-downloaded file, while ".part" is not a
// type macOS recognises.
//
// A file whose ORIGINAL name already ends in ".part" is left completely
// alone — it is natively partial, its name already satisfies the rule, and
// touching it would risk corrupting its identity.
//
// Pure logic — no engine; LibTorrentEngine drives it from the alert loop.

/// The ".part" naming rule and completion predicate, as pure functions.
enum PartFileNaming {

    /// The suffix appended to (and removed from) incomplete files.
    static let suffix = ".part"

    /// The incomplete-file name for one torrent-relative path: the suffix is
    /// appended to the LEAF component, keeping any directory components
    /// ("dir/file.mkv" -> "dir/file.mkv.part"). Torrent paths use '/' as the
    /// separator (libtorrent's file_storage contract), so splitting on '/' —
    /// not the platform separator — is the right decomposition.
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
    /// at which ".part" names are renamed back to canonical. The predicate is
    /// the libtorrent `torrent_status::state_t` set {finished = 4, seeding = 5},
    /// the same raw values `LTStatus.stateRaw` carries. `stateRaw` is
    /// state-derived and independent of the paused flag, so a PAUSED seeded
    /// torrent still reads complete (a resumed-then-paused seed must not
    /// carry ".part" names).
    ///
    /// Deliberately NOT `progress == 1.0`: libtorrent's progress counts only
    /// WANTED pieces (total_wanted_done / total_wanted, torrent.cpp:12875),
    /// so a torrent with deselected files reaches progress 1.0 while still
    /// incomplete on disk — progress alone cannot express the choice; the
    /// state set makes it explicit.
    ///
    /// KNOWN RESIDUAL: `finished = 4` means "download finished but some
    /// pieces are filtered" (torrent_status.hpp:84-87). A torrent that
    /// reaches state 4 with files still deselected is complete HERE, so the
    /// naming pass strips ".part" from ALL of its files — including the
    /// never-downloaded ones. Harmless for files never written (libtorrent
    /// creates files on first write, and zero-size creation skips priority-0
    /// files, storage_utils.cpp:700-705), but a file PARTIALLY downloaded
    /// before being deselected loses its ".part" suffix at state 4, sitting
    /// under its canonical name with partial data. Deselection is only
    /// reachable through the engine API (not the UI), and re-selecting a
    /// file returns the torrent to downloading(3), where the next pass
    /// re-applies ".part".
    static func isComplete(stateRaw: Int) -> Bool {
        stateRaw == 4 || stateRaw == 5
    }

    /// The renames to apply now, as (file index, new torrent-relative path)
    /// pairs. Pure and IDEMPOTENT: feeding this function the state its own
    /// output produced yields an EMPTY plan.
    ///
    /// `originalNames` is each file's canonical path as the .torrent declares
    /// it (the bridge's `LTFile.name`); `currentNames` is each file's CURRENT
    /// path with renames applied (`LTFile.currentName`), parallel to
    /// `originalNames`; `complete` is `isComplete(stateRaw:)`.
    ///
    /// Rules (all per file, by index):
    ///  - Mismatched array lengths -> empty plan (defensive; the bridge
    ///    guarantees parallel arrays, but a plan built from disagreeing
    ///    inputs must not rename anything).
    ///  - Original name already ends in ".part" (natively partial) -> never
    ///    touched in EITHER direction: not suffixed again (no "x.part.part"),
    ///    and never stripped at completion — stripping is keyed on the name
    ///    this rule created, below.
    ///  - Incomplete and current != expected (the ".part" name) -> rename to
    ///    the expected name. This is also the FAILURE-RETRY path: a rename
    ///    that failed earlier (file moved/locked/permission) left the current
    ///    name unrenamed, so the next trigger re-plans it. The trigger is any
    ///    alert for the torrent EXCEPT the rename-failure alert itself
    ///    (LibTorrentEngine.drainAlerts excludes file_rename_failed from the
    ///    touched set), so a persistently failing rename is re-planned once
    ///    per external trigger and never re-attempts on its own failure.
    ///  - Complete and current == expected (a name this rule created) ->
    ///    rename back to the original. Keying the strip on the EXPECTED name
    ///    (not merely "ends in .part") is what makes natively-partial files
    ///    and foreign renames safe.
    ///  - Otherwise -> no rename (already in the desired state).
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