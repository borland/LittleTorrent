// LittleTorrent — app layer: preferences model + persistence. UI code
// here must never name a bridge type.
//
// Design:
//  - `AppPreferences()` carries every default inline — it is the
//    "missing keys" value the store falls back to, field by field.
//  - `PreferencesStore` persists PER KEY (one UserDefaults key per
//    field, not one blob): a missing or corrupt key degrades exactly
//    that one field, and round-trip tests can name the field that broke.
//  - `flush()` is an exposed callable contract the shipped quit path
//    deliberately does NOT call: `UserDefaults.synchronize()` is not a
//    durability mechanism (cfprefsd's disk writes are phase-dependent),
//    while every `set()` already completes in-process at mutation time.
//    Full record in `PreferencesStore.flush()`'s doc.
//  - `TorrentStatusFilter.matches(_:)` is the ONE bucket mapping the
//    visibleRows pipeline consumes (`.active` rides `TorrentState.isActive`;
//    a nil state matches only `.all`).

import Combine
import Foundation

// MARK: - Save location

enum SaveLocation: Codable, Equatable {
    /// The app is non-sandboxed, so the chosen URL is directly usable —
    /// no security-scoped bookmarks.
    case folder(URL)
    /// The AE/panel-less add path falls back to Downloads — a rule, not
    /// a gap: a synchronous AE handler must never present a modal panel.
    case askEachTime

    /// The NO-PANEL add path's resolution. The GUI's ask flow does NOT
    /// come through here — it goes through the panel + explicit per-add
    /// override (`guiSaveFolder`).
    func resolvedDefaultSavePath() -> URL {
        switch self {
        case .folder(let url):
            return url
        case .askEachTime:
            return AppEnvironment.resolveDownloadsDirectory()
                ?? FileManager.default.homeDirectoryForCurrentUser
        }
    }
}

// MARK: - Status filter

/// Status filter buckets over `TorrentState`. `.stopped` is its own
/// bucket — a distinct user-facing fact, not something to hide inside
/// another bucket.
///
/// The raw values are the persisted form: renaming one orphans the
/// stored value (the field falls back to its default on the next load).
enum TorrentStatusFilter: String, Codable {
    case all = "all"
    case active = "active"
    case downloading = "downloading"
    case seeding = "seeding"
    case paused = "paused"
    case queued = "queued"
    case stopped = "stopped"
    case checking = "checking"
    case fetchingMetadata = "fetchingMetadata"

    /// A nil state matches only `.all` — treating it as any other bucket
    /// would encode a guess.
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
        case .stopped:
            return state == .stopped
        case .checking:
            return state == .checking || state == .checkingResumeData
        case .fetchingMetadata:
            return state == .fetchingMetadata
        }
    }
}

// MARK: - Row sort

/// Row ordering for the list. Filtering/sorting are display-only: AE
/// `list`/`count` keep reading the raw `rows`.
///
/// `.none`'s picker label is "Added Order" ("Add order" read like a
/// no-op), but the case name and persisted rawValue are deliberately
/// unchanged so preferences saved before the rename round-trip with no
/// migration.
enum RowSort: String, Codable {
    case none = "none"
    case name = "name"
    case progress = "progress"
    case state = "state"

    var menuLabel: String {
        switch self {
        case .none: return "Added Order"
        case .name: return "Name"
        case .progress: return "Progress"
        case .state: return "State"
        }
    }
}

// MARK: - Sleep prevention

/// When the computer should be kept awake. The mechanics live in
/// SleepPrevention.swift; this enum is the persisted choice and its
/// per-state predicate. Raw values are the persisted form — renaming one
/// orphans the stored value.
enum SleepPreventionMode: String, Codable, CaseIterable {
    /// The DEFAULT — a power-management behavior change is opt-in (an
    /// upgrade must never silently alter when the computer sleeps).
    case never = "never"
    case downloading = "downloading"
    case downloadingOrSeeding = "downloadingOrSeeding"

    /// User-facing copy rendered verbatim; do not reword.
    var menuLabel: String {
        switch self {
        case .never:
            return "Don't prevent sleep"
        case .downloading:
            return "Downloading: Prevent sleep while at least one torrent "
                + "is in the downloading state"
        case .downloadingOrSeeding:
            return "Downloading or Seeding"
        }
    }

    /// STATE-MAPPING DECISION: "downloading" means actively working
    /// toward completed downloads — `TorrentState.isActive` minus
    /// `.seeding` — because system sleep pauses the disk I/O and network
    /// work the transitional states do, and a machine that slept
    /// mid-re-check is the interruption this setting exists to prevent.
    /// `.seeding` is excluded here because the mode list separates the
    /// two (the third option covers it). `.paused`/`.queued`/`.stopped`
    /// do no work, and a nil state is no fact — unknown is not a guess.
    func preventsSleep(for state: TorrentState?) -> Bool {
        guard let state else {
            return false
        }
        switch self {
        case .never:
            return false
        case .downloading:
            return state.isActive && state != .seeding
        case .downloadingOrSeeding:
            return state.isActive
        }
    }
}

// MARK: - Queue-limit validation policy

/// App-layer validation policy for the queue limits. The engine accepts
/// any non-negative integer or a negative "unlimited" sentinel with no
/// documented upper bound — the band below is the app's own choice.
/// The -1 sentinel mirrors the engine's so a hand-edited plist value
/// means the same at both layers; 0 is not offerable (a 0 limit would
/// mean "pause every auto-managed torrent of this kind").
///
/// Sanitize rules (load path): -1 → unlimited (nil); 1...maximum → the
/// value; above maximum → clamped; 0 or below -1 → corrupt → the field's
/// default (per-field degrade).
enum QueueLimitPolicy {
    static let unlimitedSentinel = -1
    static let minimum = 1
    static let maximum = 1000

    static func persisted(_ limit: Int?) -> Int {
        limit ?? unlimitedSentinel
    }

    /// `fallback` is the field's DEFAULT — a corrupt value degrades to it,
    /// never to another field's value.
    static func sanitized(_ stored: Int, fallback: Int?) -> Int? {
        if stored == unlimitedSentinel { return nil }
        if stored < unlimitedSentinel || stored == 0 { return fallback }
        return min(stored, maximum)
    }
}

// MARK: - Preferences

struct AppPreferences: Codable, Equatable {
    var saveLocation: SaveLocation = AppPreferences.defaultSaveLocation

    /// Default `.never` — power-management behavior is opt-in.
    var sleepPreventionMode: SleepPreventionMode = .never

    /// Whether to show the transfer-speed overlay over the dock icon.
    /// Default true — the badge only appears while rates are non-zero.
    var showDockOverlay: Bool = true

    /// THE ONE PLACE the app's queue-limit defaults live: 3 downloads,
    /// unlimited seeds — a deliberate change from libtorrent's own
    /// `active_seeds` default of 5. Persisted as two keys (per-field
    /// degrade; -1 = unlimited, see QueueLimitPolicy).
    var queueLimits: QueueLimits = QueueLimits(maxActiveDownloads: 3, maxActiveSeeds: nil)

    /// Empty matches all.
    var nameFilter: String = ""

    var statusFilter: TorrentStatusFilter = .all

    var rowSort: RowSort = .none

    /// Owned by the list view's drag dividers. Persisted as two keys;
    /// `PreferencesStore.load()` sanitizes them into the model's absolute
    /// band (TorrentColumnWidths.sanitized).
    var columnWidths: TorrentColumnWidths = TorrentColumnWidths()

    /// Downloads via `AppEnvironment.resolveDownloadsDirectory()`, falling
    /// back to the home directory — nil-safe and prompt-free.
    static var defaultSaveLocation: SaveLocation {
        .folder(AppEnvironment.resolveDownloadsDirectory()
            ?? FileManager.default.homeDirectoryForCurrentUser)
    }
}

// MARK: - Persistence

/// Persists `AppPreferences` into a `UserDefaults` suite, one key per
/// field.
struct PreferencesStore {
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// These names are part of the persisted format: renaming one orphans
    /// the old value (the field falls back to its default on the next
    /// load).
    private enum Key {
        static let saveLocation = "saveLocation" // Data: JSON of SaveLocation
        static let sleepPreventionMode = "sleepPreventionMode" // String: rawValue
        static let showDockOverlay = "showDockOverlay" // Bool
        static let queueMaxActiveDownloads = "queueMaxActiveDownloads" // Int
        static let queueMaxActiveSeeds = "queueMaxActiveSeeds" // Int
        static let nameFilter = "nameFilter" // String
        static let statusFilter = "statusFilter" // String: rawValue
        static let rowSort = "rowSort" // String: rawValue
        static let columnStatusWidth = "columnStatusWidth" // Double: pt
        static let columnProgressWidth = "columnProgressWidth" // Double: pt
    }

    /// A missing or undecodable key degrades exactly that field to its
    /// default. Never throws: preferences are convenience state, never a
    /// startup gate.
    func load() -> AppPreferences {
        var preferences = AppPreferences()
        if let data = defaults.data(forKey: Key.saveLocation),
           let location = try? JSONDecoder().decode(SaveLocation.self, from: data) {
            preferences.saveLocation = location
        }
        if let raw = defaults.string(forKey: Key.sleepPreventionMode),
           let mode = SleepPreventionMode(rawValue: raw) {
            preferences.sleepPreventionMode = mode
        }
        if let shown = defaults.object(forKey: Key.showDockOverlay) as? Bool {
            preferences.showDockOverlay = shown
        }
        // An old preferences blob without these keys decodes to exactly
        // the documented defaults — never a degrade.
        if let stored = defaults.object(forKey: Key.queueMaxActiveDownloads) as? Int {
            preferences.queueLimits.maxActiveDownloads = QueueLimitPolicy.sanitized(
                stored, fallback: AppPreferences().queueLimits.maxActiveDownloads)
        }
        if let stored = defaults.object(forKey: Key.queueMaxActiveSeeds) as? Int {
            preferences.queueLimits.maxActiveSeeds = QueueLimitPolicy.sanitized(
                stored, fallback: AppPreferences().queueLimits.maxActiveSeeds)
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
        // The sanitized() pass clamps the pair into the model's absolute
        // band and degrades any non-finite survivor.
        if let width = defaults.object(forKey: Key.columnStatusWidth) as? Double {
            preferences.columnWidths.statusWidth = CGFloat(width)
        }
        if let width = defaults.object(forKey: Key.columnProgressWidth) as? Double {
            preferences.columnWidths.progressWidth = CGFloat(width)
        }
        preferences.columnWidths = preferences.columnWidths.sanitized()
        return preferences
    }

    /// Each key is written independently, so one field's encoding failure
    /// can never orphan the others.
    func save(_ preferences: AppPreferences) {
        // `try?` + if-let keeps the write total, though this encoding
        // cannot fail for these types.
        if let data = try? JSONEncoder().encode(preferences.saveLocation) {
            defaults.set(data, forKey: Key.saveLocation)
        }
        defaults.set(preferences.sleepPreventionMode.rawValue,
                     forKey: Key.sleepPreventionMode)
        defaults.set(preferences.showDockOverlay, forKey: Key.showDockOverlay)
        // nil (unlimited) persists as the -1 sentinel.
        defaults.set(QueueLimitPolicy.persisted(preferences.queueLimits.maxActiveDownloads),
                     forKey: Key.queueMaxActiveDownloads)
        defaults.set(QueueLimitPolicy.persisted(preferences.queueLimits.maxActiveSeeds),
                     forKey: Key.queueMaxActiveSeeds)
        defaults.set(preferences.nameFilter, forKey: Key.nameFilter)
        defaults.set(preferences.statusFilter.rawValue, forKey: Key.statusFilter)
        defaults.set(preferences.rowSort.rawValue, forKey: Key.rowSort)
        defaults.set(Double(preferences.columnWidths.statusWidth),
                     forKey: Key.columnStatusWidth)
        defaults.set(Double(preferences.columnWidths.progressWidth),
                     forKey: Key.columnProgressWidth)
    }

    /// Exposed as a callable, deliberately NOT wired into the quit path;
    /// the only caller is the durability test.
    ///
    /// `UserDefaults.synchronize()` asks cfprefsd to push pending writes
    /// to disk, but the daemon's disk writes are phase-dependent — the
    /// identical write+flush sequence landed at 1.83 s, 6.17 s, and never
    /// within 12 s across runs, and synchronize() does not measurably
    /// accelerate them (Apple's docs: "unnecessary and shouldn't be
    /// used"). It is NOT a durability mechanism, and every `set()` in
    /// `save()` already completes in-process at mutation time — a
    /// quit-path flush would add no observable durability. No durability
    /// claim may rest on it.
    func flush() {
        defaults.synchronize()
    }
}

// MARK: - Observable model

/// Single source of truth for preferences. `update(_:)` publishes AND
/// persists immediately — no debounce or background writer by design.
@MainActor
final class PreferencesModel: ObservableObject {
    /// `private(set)` — every mutation goes through `update(_:)`, so
    /// publish and persist can never diverge.
    @Published private(set) var preferences: AppPreferences

    private let store: PreferencesStore

    init(preferences: AppPreferences, store: PreferencesStore) {
        self.preferences = preferences
        self.store = store
    }

    /// HAZARD: whole-struct write — a caller holding a stale copy
    /// clobbers fields it did not mean to change. Production uses the
    /// owned-field mutations below; this form is exercised by tests only.
    func update(_ preferences: AppPreferences) {
        self.preferences = preferences
        store.save(preferences)
    }

    /// Owned-field mutation, merge-on-write: loads the store's CURRENT
    /// state, applies the one owned field, saves the merged result. The
    /// STORE is the single source of truth; in-memory copies are
    /// converged views refreshed from the merged state. Holders own
    /// disjoint fields (window → saveLocation + sleepPreventionMode +
    /// queueLimits; toolbar → the filter/sort fields; list view → column
    /// widths); all are @MainActor, so there is no true concurrency.
    func update(saveLocation: SaveLocation) {
        var merged = store.load()
        merged.saveLocation = saveLocation
        self.preferences = merged
        store.save(merged)
    }

    /// Same merge-on-write contract as `update(saveLocation:)`. The
    /// sleep-prevention watcher observes the published `preferences`, so
    /// a picker change wakes it immediately — the wake is the mechanism,
    /// the ~5 s poll is the backstop.
    func update(sleepPreventionMode: SleepPreventionMode) {
        var merged = store.load()
        merged.sleepPreventionMode = sleepPreventionMode
        self.preferences = merged
        store.save(merged)
    }

    /// Same merge-on-write contract as `update(saveLocation:)`. The
    /// dock-badge controller subscribes to the published `preferences`,
    /// so a flip takes effect immediately — no restart.
    func update(showDockOverlay: Bool) {
        var merged = store.load()
        merged.showDockOverlay = showDockOverlay
        self.preferences = merged
        store.save(merged)
    }

    /// Same merge-on-write contract as `update(saveLocation:)`. Live-apply
    /// is the caller's job (PreferencesView forwards to
    /// AppSessionHolder.applyQueueLimits); the construction side passes
    /// the loaded value into SessionSettings at session start.
    func update(queueLimits: QueueLimits) {
        var merged = store.load()
        merged.queueLimits = queueLimits
        self.preferences = merged
        store.save(merged)
    }

    /// Passes through to `PreferencesStore.flush()` — the same
    /// exposed-not-wired contract.
    func flush() {
        store.flush()
    }
}

// MARK: - Process-wide single instance

/// The ONE `PreferencesModel`/`PreferencesStore` the whole GUI shares.
///
/// Test-path guard: the hosted XCTest run launches the real app, so the
/// holder must NEVER be built against `.standard` there, or a test run
/// could read/write the real preferences domain. On any test path it is
/// built over an ephemeral suite instead. `shared` is nil only if that
/// suite could not be created (effectively unreachable); consumers stay
/// total with a documented fallback that never fires in production.
@MainActor
enum PreferencesHolder {
    static let shared: (model: PreferencesModel, store: PreferencesStore)? = makeShared()

    /// Nothing writes to it during tests: the bootstrap only loads, and
    /// the AppSessionHolder tests drive the view model read-only.
    static let testSuiteName = "com.littorrent.LittleTorrent.PreferencesHolder.XCTest"

    /// Three independent signals — ANY firing means tests are (or will be)
    /// in this process; a production GUI launch has none. `XCTestBundleInjectPath`
    /// is present from process start, so the GUI bootstrap cannot miss it
    /// regardless of injection ordering.
    ///
    /// Gotcha: `NSClassFromString("XCTestBundleInject")` is dead in the
    /// hosted setup (nil while the signals above fire) — do not
    /// resurrect it.
    static var isTestPath: Bool {
        if ProcessInfo.processInfo.environment["LT_SELFTEST"] != nil {
            return true
        }
        if ProcessInfo.processInfo.environment["XCTestBundleInjectPath"] != nil {
            return true
        }
        return NSClassFromString("XCTestCase") != nil
    }

    private static func makeShared() -> (model: PreferencesModel, store: PreferencesStore)? {
        let defaults: UserDefaults
        if isTestPath {
            guard let suite = UserDefaults(suiteName: testSuiteName) else { return nil }
            defaults = suite
        } else {
            defaults = .standard
        }
        let store = PreferencesStore(defaults: defaults)
        return (model: PreferencesModel(preferences: store.load(), store: store), store: store)
    }
}