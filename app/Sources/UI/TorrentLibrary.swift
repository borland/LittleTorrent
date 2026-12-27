// LittleTorrent — app layer: the persisted torrent library (quit/restart
// persistence requirement, improvements.md 2026-12-26).
//
// WHY THIS FILE EXISTS. The engine deliberately does NOT restore torrents on
// start: libtorrent documents that torrents are not part of session state
// (see LibTorrentEngine.start's comment — "a reload starts with zero live
// torrents; the per-torrent blobs in the same directory are the inputs for
// re-adding them"). The engine's frozen surface already provides every piece
// needed to rebuild the list in the APP layer:
//  - `SessionSettings.resumeDirectory` — the engine auto-persists each
//    torrent's fast-resume blob there as `<lowercase-id>.resume` whenever a
//    save_resume_data request completes (Torrent.saveResumeData's doc), and
//    the session state (`session-state.dat`) on start/stop;
//  - `TorrentAddOptions.resumeData` — the re-add input that restores
//    progress without re-checking from scratch;
//  - `Torrent.saveResumeData()` — the quit-path request that refreshes those
//    blobs; `TorrentStatus` — the paused/autoManaged/name/savePath facts a
//    record needs.
// So persistence is app-owned: this file persists the LIST (identity + add
// source + state), and the view model re-adds from it at launch. No Engine/
// surface change is needed.
//
// MECHANISM: one JSON file, `library.json`, in the engine's resume directory
// (the same Application Support/LittleTorrent home as the engine's own
// persistence — one persistence home, not two). NOT UserDefaults: the
// recorded empirical finding (decisions.md, piece 5a) is that cfprefsd's
// on-disk landing is phase-dependent and `synchronize()` does not accelerate
// it; a plain file write completes before the call returns, so a file store
// has no durability caveat at all — a fresh process reading the same path
// sees the write immediately, which is exactly the cross-instance/cross-
// process property the requirement needs. Writes are ATOMIC (temp file +
// replaceItem) so a crash mid-write can never corrupt the library — the
// previous good content survives.
//
// WHAT PERSISTS (per torrent, in add order):
//  - `id` — the engine-owned TorrentID (info-hash);
//  - `source` — everything needed to RE-ADD: the `.torrent` file's bytes, or
//    the magnet link. The source is captured at add time and never changes.
//  - `savePath` — where the files live (the per-add override / provider
//    result, so the restart restores the torrent to ITS folder, not the
//    session default);
//  - `name` — last observed display name ("" until a refresh saw one);
//  - `paused` / `autoManaged` — the user-visible state, derived from
//    `TorrentStatus` (`paused` = `!state.isActive`, i.e. `.paused` or
//    `.queued`; `autoManaged` from `status.autoManaged`). A PAUSED torrent
//    (Pause) is `paused=true, autoManaged=false` (the new pause takes the
//    torrent out of the queue manager's hands — it stays paused until the
//    user acts); a running torrent is `paused=false`;
//  - `stopped` — the app-level Stopped flag (2026-12-27 pause/stop fix):
//    the torrent was removed from the ENGINE's view (resume blob saved
//    first, files stay on disk) while the app keeps the record. A restart
//    restores it as a Stopped row WITHOUT re-adding it to the engine.
//    Decoding-defaults to `false` for pre-feature libraries (the record's
//    custom Codable — see the type doc).
//
// WHEN IT IS WRITTEN:
//  - on every add/remove (membership + source + savePath — a crash loses
//    only state changes made since the last write, never the list itself);
//  - on pause/stop/start (the state flags — see the view model's mutation
//    hooks);
//  - on the quit path (`TorrentListViewModel.persistTorrentStates()` —
//    refreshed state + fresh resume blobs, then the app replies to the
//    termination and exits).
// Unclean exit: the last clean-quit state is restored; libtorrent's own
// resume semantics re-check whatever data is on disk, so progress is never
// lost — only the most recent state changes may be.
//
// CORRUPTION: a missing or undecodable `library.json` loads as the empty
// list (logged to stderr) — the app starts clean rather than crashing on a
// bad file. The atomic write makes corruption a crash-theory-only scenario;
// an external edit is handled honestly.
//
// BOUNDARY DISCIPLINE (2a-Q1(a)): app-layer code in app/Sources/UI/ — pure
// Foundation, no bridge types, no engine-implementation names. The
// `<id>.resume` blob file name below RESTATES the engine's auto-persist
// layout convention (LibTorrentEngine.resumeBlobFileName — engine-internal,
// not referenceable from here); the `resume` selftest pins the engine side,
// the tests here pin this side. If the engine ever renames its blobs, both
// sites must move together.

import Foundation

// MARK: - Add source

/// What a torrent was added FROM — the durable re-add input. The engine's
/// add surface takes either the `.torrent` file's bytes or a magnet link
/// (`TorrentEngine.addTorrent(data:)` / `addMagnet(link:)`); both are
/// Codable (Data encodes as a base64 JSON string).
enum TorrentSource: Codable, Equatable {
    /// Added from a `.torrent` file: the file's exact bytes.
    case torrentFile(Data)
    /// Added from a magnet link: the link string as given.
    case magnet(String)
}

// MARK: - Record

/// One persisted torrent: identity + re-add source + the state a restart
/// must restore. Value type; `Equatable` so the round-trip tests can assert
/// whole records.
///
/// SCHEMA EVOLUTION (the `stopped` field, 2026-12-27 pause/stop fix): the
/// Codable conformance is CUSTOM so a library.json written before the field
/// existed still decodes — `stopped` defaults to `false` when the key is
/// missing. Without this, adding a REQUIRED field would make every
/// pre-existing library undecodable, and `load()`'s corruption rule would
/// drop the user's ENTIRE list to the empty state (the file store is one
/// JSON array, not per-key like PreferencesStore — there is no per-field
/// degrade). Encoding always writes the field; only decoding tolerates its
/// absence.
struct TorrentLibraryRecord: Codable, Equatable {
    /// Engine-owned torrent id (lowercase-hex info-hash string).
    var id: TorrentID
    /// The re-add input (file bytes or magnet link).
    var source: TorrentSource
    /// Where the torrent's files live.
    var savePath: URL
    /// Last observed display name ("" until a refresh has seen one).
    var name: String
    /// Whether the torrent was paused at the last write (derived from
    /// `TorrentStatus.state.isActive`: `.paused`/`.queued` are the inactive
    /// states). A STOPPED torrent also carries `paused == true` — it is
    /// kept consistent so any reader that only knows the two old flags
    /// still sees "not running".
    var paused: Bool
    /// Whether the engine managed the torrent's queue position at the last
    /// write (`TorrentStatus.autoManaged`). Meaningless while `stopped`
    /// (there is no engine presence to manage) — the value at Stop time
    /// is kept as-is rather than invented.
    var autoManaged: Bool
    /// App-level Stopped (2026-12-27 pause/stop fix): the torrent was
    /// removed from the ENGINE's view (resume blob saved first, files stay
    /// on disk) while the app keeps the record. A restart restores such a
    /// torrent as a Stopped row WITHOUT re-adding it to the engine —
    /// `restoreLibrary` branches on this flag. The existing
    /// paused+autoManaged pair cannot express it (both describe in-engine
    /// states), which is why the field exists. Decoding-defaults to
    /// `false` for pre-feature libraries (see the type doc).
    var stopped: Bool

    init(id: TorrentID, source: TorrentSource, savePath: URL, name: String,
         paused: Bool, autoManaged: Bool, stopped: Bool = false) {
        self.id = id
        self.source = source
        self.savePath = savePath
        self.name = name
        self.paused = paused
        self.autoManaged = autoManaged
        self.stopped = stopped
    }

    private enum CodingKeys: String, CodingKey {
        case id, source, savePath, name, paused, autoManaged, stopped
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(TorrentID.self, forKey: .id)
        source = try c.decode(TorrentSource.self, forKey: .source)
        savePath = try c.decode(URL.self, forKey: .savePath)
        name = try c.decode(String.self, forKey: .name)
        paused = try c.decode(Bool.self, forKey: .paused)
        autoManaged = try c.decode(Bool.self, forKey: .autoManaged)
        // The schema-evolution default: a library.json written before
        // `stopped` existed has no such key — every one of its records
        // was an in-engine torrent, so `false` is the honest decode.
        stopped = (try? c.decode(Bool.self, forKey: .stopped)) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(source, forKey: .source)
        try c.encode(savePath, forKey: .savePath)
        try c.encode(name, forKey: .name)
        try c.encode(paused, forKey: .paused)
        try c.encode(autoManaged, forKey: .autoManaged)
        try c.encode(stopped, forKey: .stopped)
    }
}

// MARK: - Store

/// Persists the torrent library as one atomic JSON file
/// (`library.json`) inside the engine's resume directory, and reads/writes
/// the engine's auto-persisted per-torrent resume blobs from the same
/// directory.
///
/// A value type over an immutable directory: every load reads the file
/// fresh, so a SECOND store instance over the same directory observes what
/// the first wrote — the cross-instance durability check the persistence
/// tests are required to use (decisions.md: the honest check is a
/// cross-instance read, never an on-disk-plist timing race).
///
/// Threading: callers are @MainActor (the view model and the bootstrap);
/// the file I/O is small and synchronous, and no locking machinery is built
/// (same reasoning as PreferencesStore — the store is not a concurrency
/// boundary).
struct TorrentLibraryStore {
    /// The persisted file's name inside the resume directory. Part of the
    /// persisted format: renaming it orphans the old library (the app would
    /// start with an empty list).
    static let libraryFileName = "library.json"

    /// The directory the library + the engine's resume blobs live in.
    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    // MARK: Library file

    /// The library file's URL.
    var libraryURL: URL {
        directory.appendingPathComponent(Self.libraryFileName)
    }

    /// The persisted records, in add order.
    ///
    /// Never throws and never crashes: a missing file (first launch) or an
    /// undecodable one (corruption) loads as the EMPTY list, with the reason
    /// logged to stderr. The app starts clean rather than gating startup on
    /// a convenience file (the same "never a startup gate" rule
    /// PreferencesStore.load documents).
    func load() -> [TorrentLibraryRecord] {
        let url = libraryURL
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode([TorrentLibraryRecord].self, from: data)
        } catch {
            Self.log("library.json could not be loaded (\(error)) — starting with an empty list")
            return []
        }
    }

    /// Writes the records atomically (temp file in the same directory +
    /// `replaceItem`), so a crash mid-write leaves the PREVIOUS good
    /// content intact — the list can never be corrupted by an unclean exit.
    ///
    /// - Returns: `true` on success; on failure the reason is logged to
    ///   stderr and `false` is returned (the quit path must not throw at
    ///   NSApp; the mutation path surfaces nothing — a failed library write
    ///   degrades the NEXT restart, not the current session).
    @discardableResult
    func save(_ records: [TorrentLibraryRecord]) -> Bool {
        let encoder = JSONEncoder()
        // Deterministic layout: easier to diff and to read by hand when
        // debugging a persistence problem.
        encoder.outputFormatting = [.prettyPrinted]
        guard let data = try? encoder.encode(records) else {
            Self.log("library records could not be encoded")
            return false
        }
        let url = libraryURL
        // FIXED temp name (not a per-call UUID): a crash between the temp
        // write and the replaceItem can then only ever leave ONE orphan
        // (`library.json.tmp`), and the NEXT save overwrites it — UUID
        // names would accumulate one permanent orphan per crash. Callers
        // are @MainActor-serial, so no two saves interleave on the name.
        let tempURL = directory.appendingPathComponent("\(Self.libraryFileName).tmp")
        do {
            try data.write(to: tempURL, options: .atomic)
            // replaceItem(at: original, withItemAt: replacement) — the
            // PREVIOUS library.json is the original, the temp file is the
            // replacement. The swap is atomic at the filesystem level: a
            // reader (this process or the next launch) sees either the old
            // or the new content, never a half-written file.
            _ = try FileManager.default.replaceItem(at: url,
                                                    withItemAt: tempURL,
                                                    backupItemName: nil,
                                                    options: [],
                                                    resultingItemURL: nil)
            return true
        } catch {
            // replaceItem throws NSFileWrapperReplaceOperationError-
            // FileNotFound when there is no previous file — that is the
            // FIRST-write case, not a failure: fall back to a plain write
            // of the (already atomically-landed) content.
            try? FileManager.default.removeItem(at: tempURL)
            do {
                try data.write(to: url, options: .atomic)
                return true
            } catch {
                Self.log("library.json could not be written to \(url.path): \(error)")
                return false
            }
        }
    }

    /// Inserts or replaces the record with the same id, preserving the
    /// existing add order (an update never reorders the list).
    func upsert(_ record: TorrentLibraryRecord) {
        var records = load()
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index] = record
        } else {
            records.append(record)
        }
        save(records)
    }

    /// Drops the record with the given id (no-op when absent). The engine's
    /// resume blob for the id is deleted too — the list is the authority:
    /// a torrent the user removed must not come back on the next launch
    /// (and an orphan blob would be dead weight either way).
    func remove(id: TorrentID) {
        var records = load()
        records.removeAll { $0.id == id }
        save(records)
        deleteResumeBlob(id: id)
    }

    // MARK: Resume blobs (the engine's auto-persisted fast-resume files)

    /// The URL of a torrent's engine-persisted resume blob:
    /// `<lowercase-id>.resume` under the resume directory — the engine's
    /// documented auto-persist layout (see the file header; the convention
    /// is restated here because the engine's own constant is
    /// engine-internal).
    func resumeBlobURL(id: TorrentID) -> URL {
        directory.appendingPathComponent(id.lowercased() + ".resume")
    }

    /// The torrent's resume blob, or nil when none has been persisted (a
    /// fresh add that never completed a save, or an unclean exit before the
    /// last clean quit's save). A corrupt/empty blob is passed through as
    /// read — the ENGINE validates it on re-add (read_resume_data rejects
    /// what it cannot use, and the view model's restore falls back to a
    /// blob-less re-add); this store does not second-guess the blob.
    func readResumeBlob(id: TorrentID) -> Data? {
        try? Data(contentsOf: resumeBlobURL(id: id))
    }

    /// Deletes the torrent's resume blob, if any. Best-effort (missing file
    /// is success).
    func deleteResumeBlob(id: TorrentID) {
        try? FileManager.default.removeItem(at: resumeBlobURL(id: id))
    }

    // MARK: Logging

    /// Reports a persistence failure on stderr — the same honest-reporting
    /// rule the engine's logPersistenceFailure follows: silence would be
    /// worse than a line.
    static func log(_ message: String) {
        FileHandle.standardError.write(
            Data("TorrentLibraryStore: \(message)\n".utf8))
    }
}
