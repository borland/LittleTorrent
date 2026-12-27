// LittleTorrent — app layer: preferences model + persistence (piece 5a,
// extended by piece 5d).
//
// Boundary discipline (2a-Q1(a)): this lives in app/Sources/UI/ and must
// never name a bridge type — only EngineLibtorrent/ touches the bridge.
// Pure value types plus a persistence facade: no engine, no views. The
// only Engine/ dependency is the frozen value type `TorrentState` (the
// status-filter bucket mapping), which the app layer may depend on.
//
// Piece 5d additions (see the sections below): `SaveLocation.
// resolvedDefaultSavePath()` (the no-panel add path's resolution),
// `PreferencesModel.update(saveLocation:)` (the preferences window's
// owned-field mutation — the single-source-of-truth resolution), and
// `PreferencesHolder` (the process-wide single instance, guarded for the
// test path per F12).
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
//  - `flush()` is an EXPOSED CALLABLE CONTRACT that the shipped quit path
//    deliberately does NOT call — step 6 was completed manually (2026-
//    12-27) and shipped without it. The quit path persists via
//    `AppSessionHolder.persistForTermination` (sleep-controller detach +
//    `persistTorrentStates()` + `TorrentEngine.saveSessionState()`, from
//    ScriptingRegistration.swift's applicationShouldTerminate) and never
//    touches preferences. WHY not flush(): the recorded 5a finding —
//    `UserDefaults.synchronize()` is NOT a durability mechanism
//    (cfprefsd's disk writes are phase-dependent; synchronize() does not
//    accelerate them), while every prefs `set()` already completes
//    in-process at mutation time. Full record: `PreferencesStore.flush()`'s
//    doc comment below.
//  - `TorrentStatusFilter.matches(_:)` is the bucket mapping. The spec
//    grants executor latitude on where it lives; it is defined here (5a)
//    so 5b's visibleRows pipeline consumes one mapping, never two:
//    `.active` rides on `TorrentState.isActive` (so `.allocating` and
//    `.moving`, which have no bucket of their own, fall into `.active`),
//    `.checking` covers `.checking` + `.checkingResumeData` (the spec
//    names this), a NIL state — no status observed yet (F3/F4) —
//    matches ONLY `.all`, and `.stopped` (added by the 2026-12-27
//    pause/stop fix) matches ONLY `TorrentState.stopped` — stopped is
//    deliberately NOT in `isActive`, so it never rides `.active`.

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

    /// The URL this save location resolves to on the NO-PANEL add path
    /// (piece 5d). Pure logic — XCTest-able (PreferencesCompositionTests):
    ///  - `.folder(url)` → that URL.
    ///  - `.askEachTime` → the F9 no-panel fallback: Downloads via
    ///    `AppEnvironment.resolveDownloadsDirectory()`, else the home
    ///    directory — the AE/panel-less default (resolution 3: a
    ///    synchronous AE handler must never present a modal panel). The
    ///    GUI's ask flow does NOT come through here — it goes through
    ///    5c's panel + explicit per-add override (`guiSaveFolder`).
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

/// Status filter buckets over `TorrentState` (breakdown-5.md
/// requirements: all / active / downloading / seeding / paused / queued /
/// checking / fetching-metadata; `.stopped` added by the 2026-12-27
/// pause/stop fix — a stopped torrent is a distinct user-facing fact,
/// not something to hide inside another bucket).
///
/// The raw values are the persisted form (UserDefaults), so they are
/// stable strings — renaming one orphans the stored value (the field
/// falls back to its default on the next load). `.stopped` is an ADDITIVE
/// case: stored values from before the fix decode exactly as before.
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

    /// Whether a torrent in `state` belongs in this bucket.
    ///
    /// Mapping (see the file header): `.active` rides on
    /// `TorrentState.isActive` (which does NOT include `.stopped` — the
    /// 2026-12-27 fix keeps stopped out of "active", so the `.stopped`
    /// bucket is the only place stopped torrents surface besides `.all`);
    /// `.checking` covers `.checking` AND `.checkingResumeData`; a nil
    /// state matches ONLY `.all` — treating nil as paused/queued/active/
    /// stopped would encode a guess that burned 2f/2i/3c (F4: there is no
    /// "unknown" case).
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

/// Row ordering for the list (breakdown-5.md resolution 5).
///
/// `.none` preserves add order — the default. Filtering/sorting are
/// display-only: AE `list`/`count` keep reading the raw `rows`
/// (resolution 7), regardless of this setting.
///
/// Label-rename decision (improvements backlog: "What is 'Add Order' in
/// the sort order dropdown? It doesn't seem to do anything"): the mode
/// WORKS — `RowSorting.sorted(.none)` returns the rows unchanged, i.e.
/// in insertion/add order — but the old "Add order" label read like a
/// no-op. It is renamed to "Added Order" (via `menuLabel` below), which
/// says what the resulting order IS. The enum case and its persisted
/// rawValue are deliberately UNCHANGED (`.none` / `"none"`): the case
/// name describes the sort KEY (no explicit key → insertion order), and
/// keeping the rawValue means preferences saved before the rename
/// round-trip with NO migration and no degrade-to-default churn
/// (`PreferencesStore.load()` decodes "none" exactly as before).
enum RowSort: String, Codable {
    case none = "none"
    case name = "name"
    case progress = "progress"
    case state = "state"

    /// The user-facing picker label for each mode (TorrentListView's Sort
    /// picker renders these). `.none`'s label is "Added Order" — the
    /// explanatory rename; the other three already said what they do.
    /// Pinned string-for-string by AppPreferencesTests
    /// (testRowSortMenuLabelsAreTheExplanatorySet).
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

/// When the computer should be kept awake while the app's torrents work
/// (enhancement, 2026-12-27: "Add a setting to prevent the computer from
/// sleeping while <downloading>"). The setting's MECHANICS (the process-wide
/// watcher, the NSProcessInfo activity assertion, the lifecycle) live in
/// SleepPrevention.swift; this enum is the persisted choice and its
/// per-torrent-state predicate.
///
/// The raw values are the persisted form (UserDefaults), so they are
/// stable strings — renaming one orphans the stored value (the field falls
/// back to its default on the next load), the same rule as
/// `TorrentStatusFilter`.
enum SleepPreventionMode: String, Codable, CaseIterable {
    /// Never hold a sleep-prevention assertion. The DEFAULT — a power-
    /// management behavior change is opt-in (an upgrade must never silently
    /// alter when the user's computer sleeps).
    case never = "never"
    /// Prevent sleep while at least one torrent matches the "downloading"
    /// mapping below.
    case downloading = "downloading"
    /// Prevent sleep while at least one torrent is downloading OR seeding.
    case downloadingOrSeeding = "downloadingOrSeeding"

    /// The user-facing picker label for each mode — the requirement's three
    /// option strings VERBATIM (the settings combo renders these; pinned
    /// string-for-string by SleepPreventionTests
    /// testMenuLabelsAreTheUsersVerbatimSet, so ANY rewording fails).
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

    /// Whether a torrent in `state` keeps the computer awake under this mode.
    ///
    /// 🔴 STATE-MAPPING DECISION (documented, 2026-12-27): "downloading"
    /// means the app is ACTIVELY WORKING toward completed downloads —
    /// `.downloading` PLUS the transitional states `.checking`,
    /// `.checkingResumeData`, `.fetchingMetadata`, `.allocating`, and
    /// `.moving` — i.e. `TorrentState.isActive` MINUS `.seeding`. Why not
    /// the literal single case: system sleep pauses the disk I/O and
    /// network work those states are doing (a re-check or a file move can
    /// run for minutes), and the user's intent — keep the computer awake
    /// while downloading — targets the app's active work, not one enum
    /// case; a machine that slept mid-re-check is exactly the interruption
    /// the setting exists to prevent. `.seeding` is excluded HERE because
    /// the requirement's option list explicitly separates downloading from
    /// seeding (the third option covers it).
    ///
    /// `.paused`, `.queued`, and `.stopped` (added by the 2026-12-27
    /// pause/stop fix; not in `isActive`) do no work — sleep interrupts
    /// nothing — and a NIL state (no refresh pass has observed one yet) is
    /// no fact: the F4 discipline (unknown is not a guess), the same rule
    /// as the status filter and the footer's active count.
    ///
    /// `.downloadingOrSeeding` is EXACTLY `TorrentState.isActive` — the
    /// established "touches the network or disk" predicate
    /// (Engine/TorrentStatus.swift), the same one the footer's active count
    /// and the toolbar's Active filter ride on, so the setting's two modes
    /// cannot drift from the app's other state semantics.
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

// MARK: - Queue-limit validation policy (2026-12-27 queue-management)

/// App-layer validation policy for the persisted/edited queue limits.
///
/// The ENGINE accepts any non-negative integer or a negative "unlimited"
/// sentinel (settings_pack.hpp @ 87b77c0:1403) with no documented upper
/// bound — the band below is the APP's own honest choice, not libtorrent's:
///  - the persisted sentinel for "unlimited" is **-1**, mirroring the
///    engine's own sentinel so a hand-edited plist value means the same
///    thing at both layers;
///  - 0 is NOT offerable (the UI's minimum is 1 — a 0 limit would mean
///    "pause every auto-managed torrent of this kind", a foot-gun no
///    control in the settings window produces);
///  - the upper bound (1000) bounds the stepper's range and the persisted
///    band; libtorrent itself has no such cap, so a stored value above it
///    clamps DOWN into the band rather than degrading (the
///    TorrentColumnWidths.sanitized precedent).
///
/// Sanitize rules (load path): -1 → unlimited (nil); 1...maximum → the
/// value; anything above maximum → clamped to maximum; 0 or below -1 →
/// CORRUPT → the field's default (per-field degrade, the house rule).
enum QueueLimitPolicy {
    /// The persisted (and engine) sentinel for "unlimited".
    static let unlimitedSentinel = -1
    /// The smallest limit a control can produce (1 = "one at a time").
    static let minimum = 1
    /// The largest limit a control can produce (the app's own band —
    /// libtorrent has no documented upper bound).
    static let maximum = 1000

    /// The persisted form of a limit: `nil` (unlimited) → the sentinel;
    /// any value → itself (write paths clamp via the UI's stepper range).
    static func persisted(_ limit: Int?) -> Int {
        limit ?? unlimitedSentinel
    }

    /// The model form of a stored value (see the type's doc for the rules).
    /// `fallback` is the field's DEFAULT — a corrupt value degrades to it,
    /// never to another field's value (the per-field rule).
    static func sanitized(_ stored: Int, fallback: Int?) -> Int? {
        if stored == unlimitedSentinel { return nil }
        if stored < unlimitedSentinel || stored == 0 { return fallback }
        return min(stored, maximum)
    }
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

    /// When to hold the sleep-prevention assertion (enhancement,
    /// 2026-12-27). Default `.never` — power-management behavior is opt-in.
    /// Owned by the PREFERENCES WINDOW (via
    /// `PreferencesModel.update(sleepPreventionMode:)`, the same
    /// merge-on-write owned-field rule as `saveLocation` — the window owns
    /// `saveLocation`, this field, and `queueLimits` (the queue-management
    /// enhancement joined the SAME holder); the toolbar owns the three
    /// filter/sort fields and the
    /// list view owns the column widths, all disjoint, all merge-on-write).
    var sleepPreventionMode: SleepPreventionMode = .never

    /// 🔴 THE ONE PLACE the app's queue-limit defaults live (2026-12-27
    /// queue-management enhancement — a later user correction of the
    /// defaults reading is a ONE-LINE change HERE). The requirement's two
    /// bullets read as: **3 simultaneous downloads** ("The app only
    /// downloads 3 torrents at a time… This is the correct default, but I
    /// would like this to be controllable in the settings screen") and
    /// **UNLIMITED seeding** ("We need a nice way to represent
    /// 'unlimited', which should be the default" — the seeding control is
    /// the one whose default that sentence governs). The unlimited seeding
    /// default is a DELIBERATE change from libtorrent's own `active_seeds`
    /// default of 5 (settings_pack.cpp @ 87b77c0:271); the downloads
    /// default of 3 coincides with libtorrent's `active_downloads` default
    /// (settings_pack.cpp @ 87b77c0:270) but is now EXPLICIT (the app used
    /// to inherit it silently). Persisted as TWO keys (one per limit —
    /// per-field degrade; -1 = unlimited sentinel, see QueueLimitPolicy);
    /// `PreferencesStore.load()` sanitizes each into the policy band.
    /// Owned by the PREFERENCES WINDOW (via
    /// `PreferencesModel.update(queueLimits:)` — the window already owns
    /// `saveLocation` + `sleepPreventionMode`; the queue limits join the
    /// same holder deliberately, same merge-on-write rule).
    var queueLimits: QueueLimits = QueueLimits(maxActiveDownloads: 3, maxActiveSeeds: nil)

    /// Case-insensitive substring filter on the display name. Default:
    /// empty (matches all).
    var nameFilter: String = ""

    /// Status bucket filter. Default: `.all`.
    var statusFilter: TorrentStatusFilter = .all

    /// Row ordering. Default: `.none` (add order; picker label
    /// "Added Order" — see the RowSort rename note above).
    var rowSort: RowSort = .none

    /// The torrent list's resizable column widths (UI bug fix,
    /// 2026-12-27). Owned by the LIST VIEW's drag dividers (the toolbar
    /// owns the three filter/sort fields, the preferences window owns
    /// `saveLocation`, `sleepPreventionMode` and `queueLimits` — a THIRD
    /// disjoint holder
    /// under the same merge-on-write rule: every writer loads the store's current state,
    /// applies only its owned field, and saves the merged result, so a
    /// width drag never clobbers a filter and vice versa). Persisted as
    /// TWO keys (one per width — the per-field degrade rule applies: a
    /// missing/corrupt/non-finite key degrades exactly that width, the
    /// other survives); `PreferencesStore.load()` sanitizes them into
    /// the model's absolute band (TorrentColumnWidths.sanitized).
    var columnWidths: TorrentColumnWidths = TorrentColumnWidths()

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
/// `flush()` is an exposed callable contract the shipped quit path
/// deliberately does NOT call — see its method doc for the recorded 5a
/// rationale (`synchronize()` is not a durability mechanism) and what the
/// quit path actually does instead.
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
        // Sleep prevention (enhancement, 2026-12-27): one key per field like
        // everything else — a corrupt/missing key degrades exactly this
        // field to `.never`, the other fields survive.
        static let sleepPreventionMode = "sleepPreventionMode" // String: rawValue
        // Queue limits (2026-12-27 queue-management enhancement): ONE key
        // per limit (Int; -1 = unlimited sentinel per QueueLimitPolicy) —
        // not one blob — so a corrupt limit degrades exactly that limit to
        // its default, the same per-field rule as every other key.
        static let queueMaxActiveDownloads = "queueMaxActiveDownloads" // Int
        static let queueMaxActiveSeeds = "queueMaxActiveSeeds" // Int
        static let nameFilter = "nameFilter" // String
        static let statusFilter = "statusFilter" // String: rawValue
        static let rowSort = "rowSort" // String: rawValue
        // The resizable list columns (UI bug fix, 2026-12-27): ONE key per
        // width (Double, pt) — not one blob — so a corrupt width degrades
        // exactly that column, the same per-field rule as every other key.
        static let columnStatusWidth = "columnStatusWidth" // Double: pt
        static let columnProgressWidth = "columnProgressWidth" // Double: pt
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
        // Sleep prevention (enhancement, 2026-12-27): a missing or corrupt
        // key degrades exactly this field to `.never` (the opt-in default);
        // the other fields load normally — the per-key rule.
        if let raw = defaults.string(forKey: Key.sleepPreventionMode),
           let mode = SleepPreventionMode(rawValue: raw) {
            preferences.sleepPreventionMode = mode
        }
        // The two queue-limit keys (2026-12-27 queue-management
        // enhancement): each degrades independently — a missing key keeps
        // the field's default (3 downloads / unlimited seeds, the single
        // documented place above); a present-but-corrupt value (0, below
        // the sentinel) degrades to the default; a stored value above the
        // band clamps down (QueueLimitPolicy.sanitized's documented
        // rules). An OLD preferences blob without these keys decodes to
        // exactly the documented defaults — never a degrade.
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
        // The two column-width keys (UI bug fix, 2026-12-27): each degrades
        // independently (a missing/non-numeric key keeps that width's
        // default); the sanitized() pass then clamps the PAIR into the
        // model's absolute band and turns any non-finite survivor into its
        // default (TorrentColumnWidths.sanitized's documented rule).
        if let width = defaults.object(forKey: Key.columnStatusWidth) as? Double {
            preferences.columnWidths.statusWidth = CGFloat(width)
        }
        if let width = defaults.object(forKey: Key.columnProgressWidth) as? Double {
            preferences.columnWidths.progressWidth = CGFloat(width)
        }
        preferences.columnWidths = preferences.columnWidths.sanitized()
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
        defaults.set(preferences.sleepPreventionMode.rawValue,
                     forKey: Key.sleepPreventionMode)
        // The two queue limits (2026-12-27 queue-management enhancement) —
        // each written independently, same per-key rule; nil (unlimited)
        // persists as the -1 sentinel.
        defaults.set(QueueLimitPolicy.persisted(preferences.queueLimits.maxActiveDownloads),
                     forKey: Key.queueMaxActiveDownloads)
        defaults.set(QueueLimitPolicy.persisted(preferences.queueLimits.maxActiveSeeds),
                     forKey: Key.queueMaxActiveSeeds)
        defaults.set(preferences.nameFilter, forKey: Key.nameFilter)
        defaults.set(preferences.statusFilter.rawValue, forKey: Key.statusFilter)
        defaults.set(preferences.rowSort.rawValue, forKey: Key.rowSort)
        // The two column widths (UI bug fix, 2026-12-27) — each written
        // independently, same per-key rule as everything above.
        defaults.set(Double(preferences.columnWidths.statusWidth),
                     forKey: Key.columnStatusWidth)
        defaults.set(Double(preferences.columnWidths.progressWidth),
                     forKey: Key.columnProgressWidth)
    }

    /// The explicit flush contract — EXPOSED as a callable, deliberately
    /// NOT wired into the quit path. Step 6 was completed manually
    /// (2026-12-27) and shipped without it; the only caller anywhere is
    /// `AppPreferencesTests.testFlushDurability`, which pins the provable
    /// half (the cross-instance read path over a saved suite — the
    /// mutation-sensitivity record lives in that file's header).
    ///
    /// WHAT THE QUIT PATH ACTUALLY DOES instead: the app delegate's
    /// `applicationShouldTerminate` (ScriptingRegistration.swift) calls
    /// `AppSessionHolder.persistForTermination` — sleep-controller
    /// detach + `persistTorrentStates()` (library + resume blobs) + the
    /// engine's `saveSessionState()` — and never touches preferences.
    ///
    /// WHY flush() is not wired — the recorded 5a empirical finding (probe
    /// record in AppPreferencesTests.swift's header, measured
    /// 2026-12-24): `UserDefaults.synchronize()` asks cfprefsd to push
    /// pending writes to disk, but the daemon's disk writes for a suite
    /// are phase-dependent — the identical write+flush sequence landed at
    /// 1.83 s, 6.17 s, and never within 12 s across runs, and
    /// synchronize() does not measurably accelerate them (Apple's docs:
    /// "unnecessary and shouldn't be used"). It is therefore NOT a
    /// durability mechanism. Meanwhile every prefs `set()` in `save()`
    /// completes IN-PROCESS at mutation time — later reads in the process
    /// see the value immediately, and the daemon writes it whenever its
    /// phase allows. A quit-path flush would add no observable durability
    /// over the write-through-every-mutation design, so the call stays as
    /// an explicit, callable contract only (harmless when nothing is
    /// pending); no durability claim anywhere may rest on it.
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
    ///
    /// 🔴 WHOLE-STRUCT WRITE (piece 5d): every field is written from the
    /// passed value, so a caller holding a STALE copy clobbers the fields
    /// it did not mean to change. In the GUI the toolbar owns
    /// `nameFilter`/`statusFilter`/`rowSort` and the preferences window
    /// owns `saveLocation` + `sleepPreventionMode` + `queueLimits` — the production caller
    /// (PreferencesView) uses the owned-field mutations below, and this
    /// whole-struct form is exercised by tests (single holder, where a
    /// clobber is impossible) only. Documented hazard; the pinning test
    /// `testWindowAndToolbarChangesNeverClobberEachOther` proves the
    /// production path safe.
    func update(_ preferences: AppPreferences) {
        self.preferences = preferences
        store.save(preferences)
    }

    /// The preferences window's OWNED-FIELD mutation (piece 5d): changes
    /// `saveLocation` ONLY, merge-on-write — loads the store's CURRENT
    /// state, applies the one owned field, saves the merged result, and
    /// refreshes this model's copy from it. A filter/sort changed via the
    /// toolbar (the OTHER holder) is therefore preserved, and the
    /// model's copy never carries stale fields into a write.
    ///
    /// Single-source-of-truth resolution (piece 5d): the STORE is the
    /// single source of truth. The two in-memory copies over it — this
    /// model's `preferences` and the view model's seeded
    /// `persistedPreferences` — are converged views, each refreshed from
    /// the merged state on its own writes. Each holder owns disjoint
    /// fields (window → `saveLocation` + `sleepPreventionMode` +
    /// `queueLimits`; toolbar →
    /// the three filter/sort fields; list view → the column widths) and
    /// every write merges against the store's current state; all holders
    /// are @MainActor, so there is no true concurrency. Pinned by
    /// `testWindowAndToolbarChangesNeverClobberEachOther`: a mutation that
    /// clobbers FAILS that test by name.
    func update(saveLocation: SaveLocation) {
        var merged = store.load()
        merged.saveLocation = saveLocation
        self.preferences = merged
        store.save(merged)
    }

    /// The preferences window's OWNED-FIELD mutation for the sleep-
    /// prevention setting (enhancement, 2026-12-27): IDENTICAL
    /// merge-on-write contract to `update(saveLocation:)` — the window's
    /// owned fields are `saveLocation`, this one, and `queueLimits`, so
    /// this changes `sleepPreventionMode`
    /// ONLY and preserves everything else (including the window's other
    /// owned fields, and the toolbar's/list view's fields) from
    /// the store's current state. Pinned by SleepPreventionTests
    /// testSleepModeChangeNeverClobbersOtherHolders.
    ///
    /// The sleep-prevention watcher (SleepPrevention.swift) observes this
    /// model's published `preferences` via a Combine subscription — a
    /// picker change wakes the watcher IMMEDIATELY (the idle-CPU gate,
    /// 2026-12-27, cancels its poll timer under .never, so the wake is the
    /// mechanism, not the ~5 s poll; the poll is the backstop), with no
    /// window required.
    func update(sleepPreventionMode: SleepPreventionMode) {
        var merged = store.load()
        merged.sleepPreventionMode = sleepPreventionMode
        self.preferences = merged
        store.save(merged)
    }

    /// The preferences window's OWNED-FIELD mutation for the queue limits
    /// (2026-12-27 queue-management enhancement): IDENTICAL
    /// merge-on-write contract to `update(saveLocation:)` — the window
    /// owns `saveLocation` + `sleepPreventionMode` + `queueLimits`
    /// (deliberately the SAME holder, not a fourth one: one window, one
    /// set of owned fields), so this changes `queueLimits` ONLY and
    /// preserves everything else from the store's current state.
    ///
    /// The LIVE-APPLY side is the caller's (PreferencesView's queue section
    /// forwards the new value to AppSessionHolder.applyQueueLimits — the
    /// engine applies it to the running session immediately); the
    /// construction side is the bootstrap, which passes the LOADED value
    /// into SessionSettings at session start (AppSessionHolder.bootstrap).
    func update(queueLimits: QueueLimits) {
        var merged = store.load()
        merged.queueLimits = queueLimits
        self.preferences = merged
        store.save(merged)
    }

    /// Passes through to `PreferencesStore.flush()` — the same
    /// exposed-not-wired contract (see there for the recorded 5a
    /// rationale and what the quit path does instead).
    func flush() {
        store.flush()
    }
}

// MARK: - Process-wide single instance (piece 5d)

/// The ONE `PreferencesModel`/`PreferencesStore` the whole GUI shares —
/// the Settings scene (⌘,), the bootstrap's composition wiring, and the
/// GUI add rule's save-location read (`guiSaveFolder`) all use THIS
/// instance (the `ScriptingAEForwarder.shared` static-holder precedent,
/// F7: a static holder created on first use, retained for the process
/// lifetime).
///
/// 🔴 Test-path guard (F12): the hosted XCTest run launches the REAL app
/// (B7), so the GUI bootstrap runs inside the test process — the holder
/// must NEVER be built against `.standard` there, or a test run could
/// read/write the real preferences domain `com.littorrent.LittleTorrent`.
/// On ANY test path the holder is built over an EPHEMERAL suite instead:
///  - `LT_SELFTEST` set — the headless harness. Its dispatch exits during
///    `LittleTorrentApp.init`, so nothing touches the holder on that path
///    anyway; the guard makes it explicit rather than relying on the exit
///    timing (the same discipline as `ScriptingAppDelegate`'s guard).
///  - An injected XCTest bundle — the hosted-run detection. Pinned by
///    `testPreferencesHolderIsGuardedForTheTestPath`, which asserts the
///    detection fires in the hosted run AND that the holder reads the
///    ephemeral suite (a marker written via a fresh instance over the
///    suite name is visible through the holder's store — a `.standard`-
///    backed holder could not see it).
///
/// `shared` is nil ONLY if the test path's ephemeral suite could not be
/// created (the daemon rejected the name — effectively unreachable; the
/// name has the same shape 5a's tests create successfully). The GUI path
/// always has the instance over `.standard`. Consumers stay total with a
/// documented F9-default fallback that never fires in production.
@MainActor
enum PreferencesHolder {
    /// The single instance: the shared model (what the preferences window
    /// and the save-path provider bind to) plus its store (what the view
    /// model writes filter/sort changes through).
    static let shared: (model: PreferencesModel, store: PreferencesStore)? = makeShared()

    /// The ephemeral suite the test path's holder uses — NEVER
    /// `.standard` (F12). Nothing writes to it during tests: the bootstrap
    /// only loads, and the AppSessionHolder tests drive the bootstrapped
    /// view model READ-ONLY against the ephemeral suite (adds, identity
    /// checks — never a filter/sort setter that would write through); no
    /// test drives the settings window, so no plist residue is expected;
    /// the guard test removes the domain + plist after probing it.
    static let testSuiteName = "com.littorrent.LittleTorrent.PreferencesHolder.XCTest"

    /// True on any test path (see the type's doc). THREE independent
    /// signals — ANY firing means tests are (or will be) in this process;
    /// a production GUI launch has none of them:
    ///  - `LT_SELFTEST` set — the headless harness (its dispatch exits
    ///    during init, so this is defense in depth).
    ///  - `XCTestBundleInjectPath` env var — xcodebuild's test-bundle
    ///    injection marker, present from process start: the EARLIEST
    ///    possible signal, so the GUI bootstrap (which runs after launch)
    ///    cannot miss it regardless of injection ordering.
    ///  - `XCTestCase` class registered — the XCTest runtime is loaded in
    ///    this process (the injected test bundle links it).
    ///
    /// 🔴 Probed empirically 2026-12-24 (piece 5d, guard-test failure →
    /// probe): the `NSClassFromString("XCTestBundleInject")` idiom is DEAD
    /// in this hosted setup — the class is nil in the hosted run while the
    /// signals above fire. Do not resurrect it; the guard test
    /// (`testPreferencesHolderIsGuardedForTheTestPath`) pins the working
    /// detection empirically.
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