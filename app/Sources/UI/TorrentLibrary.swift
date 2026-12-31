// LittleTorrent — app layer: the persisted torrent library (quit/restart
// persistence). Pure Foundation; UI code here must never name a bridge
// type.
//
// The engine deliberately does NOT restore torrents on start (libtorrent
// documents that torrents are not part of session state), so persistence
// is app-owned: this file persists the LIST (identity + add source +
// state) and the view model re-adds from it at launch.
//
// Mechanism: one JSON file, `library.json`, in the engine's resume
// directory — one persistence home, not two. NOT UserDefaults: cfprefsd's
// on-disk landing is phase-dependent and `synchronize()` does not
// accelerate it, while a plain file write completes before the call
// returns. Writes are atomic (temp file + replaceItem), so a crash
// mid-write can never corrupt the library.
//
// Corruption: a missing or undecodable file loads as the empty list
// (logged to stderr) — the app starts clean rather than crashing.
//
// The `<id>.resume` blob file name below restates the engine's
// auto-persist layout convention (its constant is engine-internal). If
// the engine ever renames its blobs, both sites must move together.

import Foundation

// MARK: - Add source

/// What a torrent was added FROM — the durable re-add input.
enum TorrentSource: Codable, Equatable {
    case torrentFile(Data)
    case magnet(String)
}

// MARK: - Record

/// One persisted torrent: identity + re-add source + the state a restart
/// must restore.
///
/// SCHEMA EVOLUTION: the Codable conformance is custom so a library.json
/// written before `stopped`/`forceStarted` existed still decodes — those
/// fields default to `false` when the key is missing. A REQUIRED field
/// would make every pre-existing library undecodable, and `load()`'s
/// corruption rule would drop the user's ENTIRE list. Encoding always
/// writes the field; only decoding tolerates its absence.
struct TorrentLibraryRecord: Codable, Equatable {
    var id: TorrentID
    var source: TorrentSource
    var savePath: URL
    /// "" until a refresh has seen one.
    var name: String
    /// A STOPPED torrent also carries `paused == true` — kept consistent
    /// so a reader that only knows the two old flags still sees "not
    /// running".
    var paused: Bool
    /// Meaningless while `stopped` — the value at Stop time is kept as-is
    /// rather than invented.
    var autoManaged: Bool
    /// App-level Stopped: removed from the ENGINE's view (resume blob
    /// saved first, files stay on disk) while the app keeps the record;
    /// restart restores it as a Stopped row without re-adding. The
    /// paused+autoManaged pair cannot express this — both describe
    /// in-engine states.
    var stopped: Bool
    /// The user force-started this torrent and nothing superseded that
    /// intent. `autoManaged == false` alone cannot express it (a
    /// user-paused torrent carries the same value), and Start on a stopped
    /// row must restore queue management for the force-started one
    /// WITHOUT re-queuing a deliberately-paused one.
    var forceStarted: Bool

    init(id: TorrentID, source: TorrentSource, savePath: URL, name: String,
         paused: Bool, autoManaged: Bool, stopped: Bool = false,
         forceStarted: Bool = false) {
        self.id = id
        self.source = source
        self.savePath = savePath
        self.name = name
        self.paused = paused
        self.autoManaged = autoManaged
        self.stopped = stopped
        self.forceStarted = forceStarted
    }

    private enum CodingKeys: String, CodingKey {
        case id, source, savePath, name, paused, autoManaged, stopped,
             forceStarted
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(TorrentID.self, forKey: .id)
        source = try c.decode(TorrentSource.self, forKey: .source)
        savePath = try c.decode(URL.self, forKey: .savePath)
        name = try c.decode(String.self, forKey: .name)
        paused = try c.decode(Bool.self, forKey: .paused)
        autoManaged = try c.decode(Bool.self, forKey: .autoManaged)
        // A library.json written before these fields existed has no such
        // key; every one of its records was in-engine and never
        // force-started, so `false` is the honest decode.
        stopped = (try? c.decode(Bool.self, forKey: .stopped)) ?? false
        forceStarted =
            (try? c.decode(Bool.self, forKey: .forceStarted)) ?? false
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
        try c.encode(forceStarted, forKey: .forceStarted)
    }
}

// MARK: - Store

/// Persists the torrent library as one atomic JSON file inside the
/// engine's resume directory, and reads/writes the engine's resume blobs
/// from the same directory.
///
/// Every load reads the file fresh, so a second store instance over the
/// same directory observes what the first wrote. No locking: callers are
/// @MainActor and the I/O is small and synchronous (same reasoning as
/// PreferencesStore).
struct TorrentLibraryStore {
    /// Part of the persisted format: renaming it orphans the old library.
    static let libraryFileName = "library.json"

    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    // MARK: Library file

    var libraryURL: URL {
        directory.appendingPathComponent(Self.libraryFileName)
    }

    /// In add order. Never throws: a missing or undecodable file loads as
    /// the EMPTY list (reason logged to stderr) — the app starts clean
    /// rather than gating startup on a convenience file.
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

    /// Atomic write (temp file + `replaceItem`): a crash mid-write leaves
    /// the previous good content intact.
    ///
    /// - Returns: `false` on failure, reason logged to stderr (the quit
    ///   path must not throw; a failed library write degrades the NEXT
    ///   restart, not the current session).
    @discardableResult
    func save(_ records: [TorrentLibraryRecord]) -> Bool {
        let encoder = JSONEncoder()
        // Deterministic layout: easier to diff by hand when debugging.
        encoder.outputFormatting = [.prettyPrinted]
        guard let data = try? encoder.encode(records) else {
            Self.log("library records could not be encoded")
            return false
        }
        let url = libraryURL
        // FIXED temp name (not a per-call UUID): a crash can only leave
        // ONE orphan and the next save overwrites it — UUID names would
        // accumulate one permanent orphan per crash. Callers are
        // @MainActor-serial, so no two saves interleave on the name.
        let tempURL = directory.appendingPathComponent("\(Self.libraryFileName).tmp")
        do {
            try data.write(to: tempURL, options: .atomic)
            // Atomic swap: a reader sees either the old or the new
            // content, never a half-written file.
            _ = try FileManager.default.replaceItem(at: url,
                                                    withItemAt: tempURL,
                                                    backupItemName: nil,
                                                    options: [],
                                                    resultingItemURL: nil)
            return true
        } catch {
            // replaceItem throws FileNotFound when there is no previous
            // file — the FIRST-write case, not a failure: fall back to a
            // plain write of the atomically-landed content.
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

    /// Preserving the existing add order (an update never reorders).
    func upsert(_ record: TorrentLibraryRecord) {
        var records = load()
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index] = record
        } else {
            records.append(record)
        }
        save(records)
    }

    /// The list is the authority: the resume blob is deleted too, so a
    /// removed torrent must not come back on the next launch.
    func remove(id: TorrentID) {
        var records = load()
        records.removeAll { $0.id == id }
        save(records)
        deleteResumeBlob(id: id)
    }

    // MARK: Resume blobs (the engine's auto-persisted fast-resume files)

    /// The convention is restated here because the engine's own constant
    /// is engine-internal.
    func resumeBlobURL(id: TorrentID) -> URL {
        directory.appendingPathComponent(id.lowercased() + ".resume")
    }

    /// nil when none has been persisted. A corrupt/empty blob is passed
    /// through as read — the ENGINE validates it on re-add; this store
    /// does not second-guess the blob.
    func readResumeBlob(id: TorrentID) -> Data? {
        try? Data(contentsOf: resumeBlobURL(id: id))
    }

    /// Best-effort (missing file is success).
    func deleteResumeBlob(id: TorrentID) {
        try? FileManager.default.removeItem(at: resumeBlobURL(id: id))
    }

    // MARK: Logging

    static func log(_ message: String) {
        FileHandle.standardError.write(
            Data("TorrentLibraryStore: \(message)\n".utf8))
    }
}
