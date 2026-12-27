// LittleTorrent — app layer: sleep-prevention watcher (enhancement,
// 2026-12-27: "Add a setting to prevent the computer from sleeping while
// <downloading>").
//
// Boundary discipline (2a-Q1(a)): app/Sources/UI/ — Foundation only, no
// bridge, no engine. The only engine dependency is the frozen value type
// `TorrentState` (via `TorrentRow.state` and the mode predicate in
// AppPreferences.swift).
//
// THREE LAYERS (the house pattern: pure derivation + thin platform
// wrapper — cf. RowPresentation, OpenContainingFolder):
//  1. `SleepPreventionMode` (AppPreferences.swift) — the persisted setting
//     and its per-torrent-state predicate; the state-mapping decision is
//     documented THERE (isActive minus seeding for "downloading"; exactly
//     isActive for "downloading or seeding").
//  2. `SleepAssertionKeeper` — the assertion STATE MACHINE as a transition
//     table over an injected `SleepAssertionRunning` seam: begin on
//     false→true, NEVER stack on true→true (one assertion for the whole
//     downloading period), end on true→false, release on quit. Unit-tested
//     with a recording fake — no system power state involved.
//  3. `SleepPreventionController` — the PROCESS-WIDE wiring: owns a 5 s
//     poll (the view model's own polling shape) that reads the view model's
//     FULL library rows and drives the keeper. AppSessionHolder retains it
//     for the process lifetime — the assertion survives the main window
//     closing (req-1's windowless-download semantics; the AppSessionHolder
//     precedent — a window-scoped watcher would drop the assertion with
//     the window, which is WRONG: downloads keep running windowless).
//
// IDLE-CPU GATING (2026-12-27 requirement: "Change this to 5 seconds, also
// only when downloading/downloading-or-seeding, per the configuration
// setting"): the poll runs ONLY while the SETTING is one of the two
// enabling values (.downloading / .downloadingOrSeeding) — .never (the
// default) runs NO timer at all. The requirement's phrase names the two
// SETTING values, not a live-state condition, and the setting-gated reading
// is the only non-self-defeating one: the poll IS the detection mechanism
// for the transition into "downloading" — a design that polled only while
// the condition already held could never detect its own start. The one
// live-state clause in the gate is the RELEASE side: while an assertion is
// HELD, the poll keeps running even under .never, so the held assertion is
// released on the next tick instead of lingering (a held-then-.never library
// converges to no-timer + no-assertion without depending on the wake path).
// A Settings-window mode change wakes the gate IMMEDIATELY (the controller
// subscribes to the preferences model's published `preferences`) — the 5 s
// poll is the backstop for ROW changes (a download starting/finishing takes
// effect within ~5 s + the view model's own ~1 s tick), not for setting
// changes.

import Combine
import Foundation

// MARK: - Assertion runner seam

/// Opaque handle to a begun activity assertion. Identity-only: the keeper
/// stores the token `begin` returned and hands the SAME instance back to
/// `end` (the transition table's "end releases the held assertion" rule is
/// testable by token identity with a fake runner).
final class SleepAssertionToken {
    /// The native handle — the object `NSProcessInfo.beginActivity`
    /// returned (nil for test doubles; the real runner never ends a token
    /// without it). Typed `NSObjectProtocol` because that is the SDK's
    /// Swift import of the activity token (`id <NSObject>` — verified by
    /// the compiler against the macOS 27.2 SDK: `endActivity(_:)` takes
    /// `any NSObjectProtocol`, not `Any`).
    let native: (any NSObjectProtocol)?

    init(native: (any NSObjectProtocol)? = nil) {
        self.native = native
    }
}

/// The injectable seam the keeper's transition table runs against: the
/// production implementation is `SystemSleepAssertionRunner` below; tests
/// inject a recording fake (SleepPreventionTests) and never touch system
/// power state.
protocol SleepAssertionRunning: AnyObject {
    /// Begins the assertion; returns the token `end` needs.
    func begin(reason: String) -> SleepAssertionToken
    /// Ends the assertion the token names.
    func end(_ token: SleepAssertionToken)
}

/// The real runner: an `NSProcessInfo` activity assertion.
///
/// 🔴 SDK CITATION (macOS 27.2 SDK, Foundation.framework/Headers/
/// NSProcessInfo.h — verified on this host, 2026-12-27):
///  - `NSActivityIdleSystemSleepDisabled = (1ULL << 20)` — "A flag to
///    prevent idle sleep." This is the bit that keeps the SYSTEM awake.
///    The display has its OWN separate bit —
///    `NSActivityIdleDisplaySleepDisabled = (1ULL << 40)`, "A flag to
///    require the screen to stay powered on" — which we deliberately do
///    NOT set: the requirement is to keep the COMPUTER awake while
///    downloading, not the display (keeping the screen on would be an
///    unrequested power drain).
///  - `NSActivityBackground = 0x000000FFULL` — work "not as the direct
///    result of user request"; the header's own taxonomy puts "automatic
///    downloading of files" in the Background category. Chosen OVER
///    `NSActivityUserInitiated` (= 0x00FFFFFF | IdleSystemSleepDisabled),
///    which would ALSO drag in `NSActivitySuddenTerminationDisabled`
///    (1<<14) and `NSActivityAutomaticTerminationDisabled` (1<<15) —
///    termination behavior the user did not ask for.
///    `[.background, .idleSystemSleepDisabled]` is the MINIMUM combination
///    that does the job: background-work semantics plus exactly the one
///    sleep bit.
///  - The header's warning — "be sure not to forget to end activities that
///    disable sleep" — is honored by the two end points: the keeper's
///    true→false transition and `release()`, and the controller's
///    `detach()` on the quit path (AppSessionHolder.persistForTermination).
///
/// Surface note: the macOS declaration is `beginActivity(options:reason:)`
/// (the NSProcessInfoActivity category declares ONLY the options/reason
/// form — there is NO `userBehavior:` parameter on macOS; that spelling is
/// the iOS one). `beginActivity` returns the activity token object;
/// `endActivity(_:)` takes it back (the header: "If your app deallocates
/// the object before the endActivity(_:) call, the activity ends
/// automatically" — we end explicitly instead, never relying on dealloc).
final class SystemSleepAssertionRunner: SleepAssertionRunning {
    func begin(reason: String) -> SleepAssertionToken {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.background, .idleSystemSleepDisabled],
            reason: reason)
        return SleepAssertionToken(native: activity)
    }

    func end(_ token: SleepAssertionToken) {
        // A token without a native handle is a test double's — nothing to
        // end. The real runner's tokens always carry one.
        guard let native = token.native else { return }
        ProcessInfo.processInfo.endActivity(native)
    }
}

// MARK: - The pure global condition

/// The PURE condition the watcher evaluates: at least one row's state
/// matches the mode. A free-standing pure enum (not a member of the
/// @MainActor controller) so it is unit-testable from any context — the
/// house pattern (pure derivations + thin platform wrappers).
///
/// The aggregation philosophy is GLOBAL (LibraryTotals.swift's seam rule):
/// `rows` is the FULL library — `rows.contains`, never a per-view count.
/// A filter that hides every matching torrent must NOT release the
/// assertion (the downloads are still running); the controller's
/// `refresh()` is the only production caller and feeds it `viewModel.rows`
/// — NEVER `visibleRows`. Pinned by SleepPreventionTests
/// testConditionHoldsAggregatesGloballyOverRows (pure) and
/// testControllerWiringTracksTheLibraryGlobally (filter independence, by
/// name).
enum SleepPreventionCondition {
    static func holds(rows: [TorrentRow], mode: SleepPreventionMode) -> Bool {
        rows.contains { mode.preventsSleep(for: $0.state) }
    }
}

// MARK: - The assertion state machine

/// The assertion STATE MACHINE (the enhancement's lifecycle contract), as
/// a transition table over the injected runner seam:
///
///   condition    token held    action
///   ----------   ----------    ------------------------------
///   false        no            none   (false→false: no-op)
///   true         no            begin  (false→true: begin)
///   true         yes           none   (true→true: NEVER STACK — one
///                                       assertion for the whole
///                                       downloading period; a stacking
///                                       machine would leak one assertion
///                                       per poll tick)
///   false        yes           end    (true→false: release)
///
/// `release()` is the quit-side end: ends whatever is held, no-op when
/// nothing is (idempotent — detach may run after a true→false already
/// ended it). The table is unit-tested with a recording fake
/// (SleepPreventionTests); the real NSProcessInfo call is probed lightly
/// and SEPARATELY (documented there: what the probe proves — the SDK
/// accepts the option combination and the token pairs — and what it cannot
/// prove: that sleep is actually prevented, which is user-eyeball).
final class SleepAssertionKeeper {
    private let runner: SleepAssertionRunning
    private var token: SleepAssertionToken?

    init(runner: SleepAssertionRunning) {
        self.runner = runner
    }

    /// Whether an assertion is currently held.
    var isHolding: Bool { token != nil }

    /// Applies ONE evaluation of the condition to the transition table
    /// (see the type doc). `reason` is used only when beginning.
    func update(condition: Bool, reason: String) {
        if condition {
            // true→true keeps the ONE held assertion (no stacking).
            if token == nil {
                token = runner.begin(reason: reason)
            }
        } else if let held = token {
            // true→false: release.
            runner.end(held)
            token = nil
        }
        // false→false (and false→no-token): no-op — both branches above
        // fall through with nothing held.
    }

    /// The quit-side end: releases the held assertion, if any. Idempotent.
    func release() {
        if let held = token {
            runner.end(held)
            token = nil
        }
    }
}

// MARK: - The process-wide watcher

/// The sleep-prevention WATCHER: process-wide (AppSessionHolder retains it
/// for the process lifetime — closing the main window must NOT drop the
/// assertion, because downloads keep running windowless: req-1's semantics,
/// the AppSessionHolder precedent), polling on a 5 s cadence and driving
/// the keeper. IDLE-GATED (2026-12-27): the poll runs only while the
/// SETTING enables sleep prevention (.downloading / .downloadingOrSeeding)
/// or an assertion is still held and needs releasing — see the file header's
/// gating note for why the setting-gated reading is the non-self-defeating
/// one.
///
/// 🔴 GLOBAL-STATE SEAM (the footer's discipline, LibraryTotals.swift): the
/// condition reads `viewModel.rows` — the FULL library — NEVER
/// `visibleRows` (the filtered display list). A name/status filter that
/// hides every downloading torrent must NOT release the assertion: the
/// downloads are still running. Pinned by SleepPreventionTests'
/// filter-independence wiring test (rewiring `refresh()` to `visibleRows`
/// fails it by name).
///
/// Event source (decision, 2026-12-27; amended by the idle-CPU gate): the
/// view model's `rows` are refreshed by ITS polling timer (`startPolling`,
/// called once at bootstrap — itself idle-gated since the same
/// requirement, but the gate's wake web keeps it converging; the timer
/// lives on the view model, which AppSessionHolder retains — so it keeps
/// firing with the window CLOSED). This controller runs its OWN 5 s timer
/// (the view model's `startPolling` shape: Timer + Task hop to the main
/// actor) and READS the current rows each tick — no engine-surface change
/// was needed (the frozen `TorrentStatus` already carries per-torrent
/// state), and NO new awaits anywhere near the refresh-race invariant
/// (refreshStatuses is untouched; the controller only reads `rows`).
/// Mode changes made in the Settings window wake the gate IMMEDIATELY:
/// the controller subscribes to `preferencesModel.$preferences` and
/// re-evaluates on every published change (the Task hop lands the NEW
/// value — @Published fires willSet, so the sink itself must not read the
/// model synchronously). The 5 s poll is the backstop, not the mechanism,
/// for setting changes.
///
/// Worst-case assertion-start latency is ~6 s (the view model's ~1 s tick
/// lands the state, this controller's 5 s tick reads it) — immaterial for
/// sleep prevention, and the boot path closes the gap: `start()` evaluates
/// SYNCHRONOUSLY once, and AppSessionHolder wires it AFTER the library
/// restore, so a relaunch with downloading torrents holds immediately.
///
/// Test path: AppSessionHolder wires this controller ONLY off the test
/// path (the `PreferencesHolder.isTestPath` guard — the hosted XCTest run
/// launches the REAL app, so a test-driven torrent must never mutate the
/// test process's power-management state; the same F12 discipline as the
/// library-restore guard). The keeper's logic and the wiring are
/// unit-tested directly with the recording fake instead.
@MainActor
final class SleepPreventionController {

    /// The poll cadence in seconds (5 s — the 2026-12-27 idle-CPU
    /// requirement, raised from 1 s). Exposed for the unit pin
    /// `testSleepPollIntervalIs5Seconds`.
    static let pollInterval: TimeInterval = 5.0

    private let viewModel: TorrentListViewModel
    private let preferencesModel: PreferencesModel
    private let keeper: SleepAssertionKeeper

    /// The 5 s poll timer, or nil when not polling (the SETTING gate can
    /// cancel it — see `updatePollGate`). Main-actor only (the view model's
    /// `pollTimer` shape).
    private var pollTimer: Timer?

    /// The settings-window wake subscription (idle-CPU gate): re-evaluates
    /// on every published preference change, so a mode flip into/out of
    /// .never takes effect IMMEDIATELY instead of waiting for a timer that
    /// the gate may have cancelled. Cancelled by `detach()`.
    private var preferencesCancellable: AnyCancellable?

    /// Whether the poll timer is currently scheduled. Internal (not private)
    /// for the gate unit pins — observing the gate's DECISION, not timer
    /// timing (the house rule).
    var isPolling: Bool { pollTimer != nil }

    /// Set by `detach()`: a later in-flight timer Task (already scheduled
    /// before the invalidate) must NOT resurrect the assertion after the
    /// quit-path release. Reset by `start()`.
    private var isDetached = false

    init(
        viewModel: TorrentListViewModel,
        preferencesModel: PreferencesModel,
        keeper: SleepAssertionKeeper
    ) {
        self.viewModel = viewModel
        self.preferencesModel = preferencesModel
        self.keeper = keeper
    }

    /// Starts the poll AND evaluates once SYNCHRONOUSLY first, so the
    /// assertion state matches the library at wiring time (AppSessionHolder
    /// calls this after the library restore — a relaunch with downloading
    /// torrents holds immediately, no poll gap). Idempotent: starting while
    /// running replaces the timer and the subscription (the view model's
    /// `startPolling` rule). The timer itself is subject to the SETTING
    /// gate (`updatePollGate`): a .never library with nothing held starts
    /// NO timer.
    func start() {
        stop()
        isDetached = false
        // The settings-window wake (file header): @Published fires on
        // willSet, so the sink must NOT read the model synchronously — the
        // Task hop lands after the publisher's set completes, seeing the
        // NEW value. (The subscription's immediate initial emission simply
        // schedules one extra evaluation — harmless: the keeper's table
        // never stacks.)
        preferencesCancellable = preferencesModel.$preferences
            .sink { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        refresh()
    }

    /// Stops the poll timer. Safe to call when not polling. Does NOT
    /// release the assertion (that is `detach()`'s job — stop/start is the
    /// timer lifecycle, detach is the teardown).
    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// One evaluation: reads the LIVE rows + mode and applies the keeper's
    /// transition table, then re-evaluates the poll gate. Public for tests —
    /// the house rule (the view model's polling doc): tests drive the
    /// evaluation directly and never assert on timer timing.
    func refresh() {
        guard !isDetached else { return }
        // 🔴 GLOBAL seam: `rows`, the FULL library — never `visibleRows`
        // (the type doc's filter-independence rule).
        let rows = viewModel.rows
        let mode = preferencesModel.preferences.sleepPreventionMode
        keeper.update(
            condition: SleepPreventionCondition.holds(rows: rows, mode: mode),
            reason: Self.reasonText(for: mode))
        // Idle-CPU gate: re-evaluated after EVERY evaluation — a mode flip
        // to .never that released a held assertion lands here and cancels
        // the timer in the same pass.
        updatePollGate()
    }

    /// The SETTING gate's arm/disarm half (2026-12-27 idle-CPU requirement;
    /// the reading is documented in the file header): the timer runs while
    /// the setting is one of the two enabling values, OR while an assertion
    /// is still held (the release side — a held-then-.never library must
    /// converge to no-assertion + no-timer on its own, not depend on the
    /// wake path). `.never` with nothing held runs NO timer; the wake
    /// subscription re-arms it the moment the setting flips back.
    private func updatePollGate() {
        let mode = preferencesModel.preferences.sleepPreventionMode
        let shouldPoll = mode != .never || keeper.isHolding
        if shouldPoll {
            guard pollTimer == nil else { return }
            pollTimer = Timer.scheduledTimer(
                withTimeInterval: Self.pollInterval, repeats: true) {
                [weak self] _ in
                // The timer fires on the main run loop; hop the evaluation
                // back onto the main actor (the controller's isolation) —
                // the view model's own timer's shape.
                Task { @MainActor in self?.refresh() }
            }
        } else {
            stop()
        }
    }

    /// The teardown: stops the poll AND releases any held assertion (the
    /// quit path — AppSessionHolder.persistForTermination calls this; the
    /// SDK header's "end activities that disable sleep" rule). Idempotent,
    /// and safe with nothing held (the quit path must never throw). Also
    /// cancels the settings-window wake subscription — a detached
    /// controller must never be woken again (the isDetached guard would
    /// swallow the evaluation anyway; the cancel keeps the subscription
    /// from outliving the controller).
    func detach() {
        isDetached = true
        preferencesCancellable?.cancel()
        preferencesCancellable = nil
        stop()
        keeper.release()
    }

    /// The assertion's reason string (debugging-visible; the SDK header
    /// calls it "a string used in debugging to indicate the reason the
    /// activity began"). `.never` never begins, so its string is never
    /// passed to the system — it exists for exhaustiveness.
    static func reasonText(for mode: SleepPreventionMode) -> String {
        switch mode {
        case .never:
            return "LittleTorrent sleep prevention is off"
        case .downloading:
            return "LittleTorrent is downloading torrents"
        case .downloadingOrSeeding:
            return "LittleTorrent is downloading or seeding torrents"
        }
    }
}