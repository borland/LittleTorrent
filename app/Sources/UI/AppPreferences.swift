// LittleTorrent — app layer: preferences model + persistence (piece 5a).
//
// Boundary discipline (2a-Q1(a)): this lives in app/Sources/UI/ and must
// never name a bridge type — only EngineLibtorrent/ touches the bridge.
// Pure value types plus a persistence facade: no engine, no views. The
// only Engine/ dependency is the frozen value type `TorrentState` (the
// status-filter bucket mapping), which the app layer may depend on.
//
// Design (breakdown-5.md §5a):
//  - `SaveLocation`, `TorrentStatusFilter`, `RowSort`, and `AppPreferences`
//    are Codable value types. `AppPreferences` carries every default
//    inline, so `AppPreferences()` is the "missing keys" value the store
//    falls back to, field by field. The default save location is the F9
//    pattern: Downloads via `AppEnvironment.resolveDownloadsDirectory()`
//    with the bootstrap's nil-safe home-dir fallback (mirrors
//    TorrentListView's bootstrap).
//  - `PreferencesStore` persists PER KEY — one UserDefaults key per
//    field, not one blob. A missing or corrupt key degrades exactly that
//    one field to its default, and the round-trip tests can name the
//    field that broke (the 5a mutation-prove requirement).
//  - `flush()` is the explicit durability point — step 6's pre-exit hook,
//    to be called alongside `TorrentEngine.saveSessionState()` before the
//    app quits (breakdown-5.md resolution 2 / cross-step assumption).
//    Step 5 deliberately wires NO quit path; do not add one here.
//  - `TorrentStatusFilter.matches(_:)` is the bucket mapping. The spec
//    grants executor latitude on where it lives; it is defined here (5a)
//    so 5b's visibleRows pipeline consumes one mapping, never two:
//    `.active` rides on `TorrentState.isActive` (so `.allocating` and
//    `.moving`, which have no bucket of their own, fall into `.active`),
//    `.checking` covers `.checking` + `.checkingResumeData` (the spec
//    names this), and a NIL state — no status observed yet (F3/F4) —
//    matches ONLY `.all`.

import Combine
import Foundation

// MARK: - Save location

/// Where newly added torrents' files go.
enum SaveLocation: Codable, Equatable {
    /// A fixed folder chosen by the user. The app is non-sandboxed
    /// (breakdown-5.md resolution 1), so the chosen URL is directly
    /// usable — no security-scoped bookmarks.
    case folder(URL)
    /// The GUI add path presents a folder chooser before each add (5c).
    /// The AE/panel-less add path falls back to Downloads — a recorded
    /// rule, not a gap (breakdown-5.md "Executor risks": a synchronous
    /// AE handler must never present a modal panel).
    case askEachTime
}

// MARK: - Status filter

/// Status filter buckets over `TorrentState` (breakdown-5.md
/// requirements: all / active / downloading / seeding / paused / queued /
/// checking / fetching-metadata).
///
/// The raw values are the persisted form (UserDefaults), so they are
/// stable strings — renaming one orphans the stored value (the field
/// falls back to its default on the next load).
enum TorrentStatusFilter: String, Codable {
    case all = "all"
    case active = "active"
    case downloading = "downloading"
    case seeding = "seeding"
    case paused = "paused"
    case queued = "queued"
    case checking = "checking"
    case fetchingMetadata = "fetchingMetadata"

    /// Whether a torrent in `state` belongs in this bucket.
    ///
    /// Mapping (see the file header): `.active` rides on
    /// `TorrentState.isActive`; `.checking` covers `.checking` AND
    /// `.checkingResumeData`; a nil state matches ONLY `.all` — treating
    /// nil as paused/queued/active would encode a guess that burned
    /// 2f/2i/3c (F4: there is no "unknown" case).
    func matches(_ state: TorrentState?) -> Bool {
        guard let state else {
            return self == .all
        }
        switch self {
        case .all:
            return true
        case .active:
            return state.isActive
        case .downloading:
            return state == .downloading
        case .seeding:
            return state == .seeding
        case .paused:
            return state == .paused
        case .queued:
            return state == .queued
        case .checking:
            return state == .checking || state == .checkingResumeData
        case .fetchingMetadata:
            return state == .fetchingMetadata
        }
    }
}

// MARK: - Row sort

/// Row ordering for the list (breakdown-5.md resolution 5).
///
/// `.none` preserves add order — the default. Filtering/sorting are
/// display-only: AE `list`/`count` keep reading the raw `rows`
/// (resolution 7), regardless of this setting.
enum RowSort: String, Codable {
    case none = "none"
    case name = "name"
    case progress = "progress"
    case state = "state"
}

// MARK: - Preferences

/// The user's persisted preferences (breakdown-5.md §5a).
///
/// Every field carries its default inline, so `AppPreferences()` is the
/// all-defaults value. The `Codable` conformance is synthesized for the
/// value type's sake; `PreferencesStore` persists per key, never as one
/// blob (see the file header).
struct AppPreferences: Codable, Equatable {
    /// Where new torrents save. Default: the user's Downloads folder,
    /// resolved nil-safe with the home-dir fallback (F9).
    var saveLocation: SaveLocation = AppPreferences.defaultSaveLocation

    /// Case-insensitive substring filter on the display name. Default:
    /// empty (matches all).
    var nameFilter: String = ""

    /// Status bucket filter. Default: `.all`.
    var statusFilter: TorrentStatusFilter = .all

    /// Row ordering. Default: `.none` (add order).
    var rowSort: RowSort = .none

    /// The F9 default save location: Downloads via
    /// `AppEnvironment.resolveDownloadsDirectory()`, falling back to the
    /// home directory when Downloads is unresolvable (nil-safe and
    /// prompt-free — the bootstrap's pattern, TorrentListView).
    static var defaultSaveLocation: SaveLocation {
        .folder(AppEnvironment.resolveDownloadsDirectory()
            ?? FileManager.default.homeDirectoryForCurrentUser)
    }
}

// MARK: - Persistence

/// Persists `AppPreferences` into a `UserDefaults` suite, one key per
/// field (see the file header for why per-key).
///
/// `flush()` is the explicit durability point: step 6's pre-exit hook,
/// to be called alongside `TorrentEngine.saveSessionState()` before the
/// app quits (breakdown-5.md resolution 2). Step 5 wires NO quit path.
struct PreferencesStore {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// One key per field. These names are part of the persisted format:
    /// renaming one orphans the old value (the field falls back to its
    /// default on the next load).
    private enum Key {
        static let saveLocation = "saveLocation" // Data: JSON of SaveLocation
        static let nameFilter = "nameFilter" // String
        static let statusFilter = "statusFilter" // String: rawValue
        static let rowSort = "rowSort" // String: rawValue
    }

    /// The persisted preferences, field by field.
    ///
    /// A missing key — or one present but undecodable (a corrupt value) —
    /// degrades exactly that field to its `AppPreferences` default; the
    /// other fields load normally. `load()` never throws: preferences
    /// are convenience state, never a startup gate.
    func load() -> AppPreferences {
        var preferences = AppPreferences()
        if let data = defaults.data(forKey: Key.saveLocation),
           let location = try? JSONDecoder().decode(SaveLocation.self, from: data) {
            preferences.saveLocation = location
        }
        if let name = defaults.string(forKey: Key.nameFilter) {
            preferences.nameFilter = name
        }
        if let raw = defaults.string(forKey: Key.statusFilter),
           let filter = TorrentStatusFilter(rawValue: raw) {
            preferences.statusFilter = filter
        }
        if let raw = defaults.string(forKey: Key.rowSort),
           let sort = RowSort(rawValue: raw) {
            preferences.rowSort = sort
        }
        return preferences
    }

    /// Writes every field. Each key is written independently, so one
    /// field's encoding failure can never orphan the others (the failed
    /// field degrades to its default on the next load).
    func save(_ preferences: AppPreferences) {
        // SaveLocation's JSON encoding cannot fail for these types;
        // `try?` + if-let keeps the write total anyway.
        if let data = try? JSONEncoder().encode(preferences.saveLocation) {
            defaults.set(data, forKey: Key.saveLocation)
        }
        defaults.set(preferences.nameFilter, forKey: Key.nameFilter)
        defaults.set(preferences.statusFilter.rawValue, forKey: Key.statusFilter)
        defaults.set(preferences.rowSort.rawValue, forKey: Key.rowSort)
    }

    /// The explicit durability point — step 6's pre-exit hook.
    ///
    /// `UserDefaults.synchronize()` asks the preferences daemon to push
    /// pending writes to disk now. Apple's docs call the method
    /// "unnecessary and shouldn't be used" — the daemon persists on its
    /// own schedule. Measured 2026-12-24 (probe record in
    /// AppPreferencesTests.swift's header): the daemon's disk writes for
    /// a suite are phase-dependent (the identical write+flush sequence
    /// landed at 1.83 s, 6.17 s, and never within 12 s across runs), and
    /// synchronize() does not measurably accelerate them. This project
    /// keeps the call as the documented, callable flush contract step 6
    /// wires into the quit path — the intent is explicit and the call is
    /// harmless when nothing is pending — but no step-5 claim may rest
    /// on it forcing a timely disk write.
    func flush() {
        defaults.synchronize()
    }
}

// MARK: - Observable model

/// The single source of truth for preferences (breakdown-5.md §5a):
/// 5c/5d's controls bind to `preferences`; 5b seeds its filter/sort
/// state from it. `update(_:)` publishes AND persists immediately —
/// there is no debounce or background writer by design (the spec's
/// immediate write-through rule).
@MainActor
final class PreferencesModel: ObservableObject {
    /// The current preferences. Published so SwiftUI re-renders on
    /// `update`; `private(set)` — every mutation goes through
    /// `update(_:)`, so publish and persist can never diverge.
    @Published private(set) var preferences: AppPreferences

    private let store: PreferencesStore

    init(preferences: AppPreferences, store: PreferencesStore) {
        self.preferences = preferences
        self.store = store
    }

    /// Publishes the new value AND persists it immediately.
    func update(_ preferences: AppPreferences) {
        self.preferences = preferences
        store.save(preferences)
    }

    /// Passes through to `PreferencesStore.flush()` — step 6's pre-exit
    /// hook (same contract; see there).
    func flush() {
        store.flush()
    }
}