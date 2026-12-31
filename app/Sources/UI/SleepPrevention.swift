// LittleTorrent — app layer: sleep-prevention watcher. UI code here must
// never name a bridge type.
//
// Layers: `SleepPreventionMode` (AppPreferences.swift — the persisted
// setting and its predicate), `SleepAssertionKeeper` (the assertion state
// machine over an injected seam), `SleepPreventionController` (process-wide
// 5 s poll). AppSessionHolder retains the controller for the process
// lifetime — the assertion must survive the main window closing, since
// downloads keep running windowless.
//
// IDLE-CPU GATING: the poll runs only while the SETTING is one of the two
// enabling values — .never runs no timer. The gate names setting values,
// not a live-state condition, because the poll IS the detection mechanism
// for the transition into "downloading": polling only while the condition
// already held could never detect its own start. The exception is the
// release side: while an assertion is held, the poll keeps running even
// under .never so the held assertion is released on the next tick. A
// Settings-window mode change wakes the gate immediately via a subscription
// to the published preferences; the 5 s poll is the backstop for row
// changes, not setting changes.

import Combine
import Foundation

// MARK: - Assertion runner seam

/// Identity-only handle: the keeper hands the SAME instance `begin`
/// returned back to `end`, testable by token identity with a fake runner.
final class SleepAssertionToken {
    /// nil for test doubles. Typed `NSObjectProtocol` because that is the
    /// SDK's Swift import of the activity token (`endActivity(_:)` takes
    /// `any NSObjectProtocol`, not `Any`).
    let native: (any NSObjectProtocol)?

    init(native: (any NSObjectProtocol)? = nil) {
        self.native = native
    }
}

/// Injectable seam: tests inject a recording fake and never touch system
/// power state.
protocol SleepAssertionRunning: AnyObject {
    func begin(reason: String) -> SleepAssertionToken
    func end(_ token: SleepAssertionToken)
}

/// The real runner: an `NSProcessInfo` activity assertion.
///
/// Option notes (NSProcessInfo.h):
///  - `.idleSystemSleepDisabled` keeps the SYSTEM awake; the display has
///    its own bit (`.idleDisplaySleepDisabled`), deliberately NOT set —
///    keeping the screen on would be unrequested power drain.
///  - `.background` is chosen over `.userInitiated`, which would also
///    drag in sudden/automatic-termination-disabled — termination behavior
///    the user did not ask for. `[.background, .idleSystemSleepDisabled]`
///    is the minimum combination that does the job.
///  - macOS declares `beginActivity(options:reason:)` only — there is no
///    `userBehavior:` parameter (that spelling is iOS).
///  - The header's warning ("be sure not to forget to end activities that
///    disable sleep") is honored by the keeper's transitions and the
///    controller's quit-path `detach()`.
final class SystemSleepAssertionRunner: SleepAssertionRunning {
    func begin(reason: String) -> SleepAssertionToken {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.background, .idleSystemSleepDisabled],
            reason: reason)
        return SleepAssertionToken(native: activity)
    }

    func end(_ token: SleepAssertionToken) {
        // A token without a native handle is a test double's.
        guard let native = token.native else { return }
        ProcessInfo.processInfo.endActivity(native)
    }
}

// MARK: - The pure global condition

/// At least one row's state matches the mode. GLOBAL: `rows` is the FULL
/// library — a filter that hides every matching torrent must NOT release
/// the assertion (the downloads are still running).
enum SleepPreventionCondition {
    static func holds(rows: [TorrentRow], mode: SleepPreventionMode) -> Bool {
        rows.contains { mode.preventsSleep(for: $0.state) }
    }
}

// MARK: - The assertion state machine

/// The assertion state machine over the injected runner seam: begin on
/// false→true, NEVER stack on true→true (one assertion for the whole
/// downloading period — a stacking machine would leak one assertion per
/// poll tick), end on true→false. `release()` is the quit-side end,
/// idempotent.
final class SleepAssertionKeeper {
    private let runner: SleepAssertionRunning
    private var token: SleepAssertionToken?

    init(runner: SleepAssertionRunning) {
        self.runner = runner
    }

    /// Whether an assertion is currently held.
    var isHolding: Bool { token != nil }

    /// `reason` is used only when beginning.
    func update(condition: Bool, reason: String) {
        if condition {
            if token == nil {
                token = runner.begin(reason: reason)
            }
        } else if let held = token {
            runner.end(held)
            token = nil
        }
    }

    func release() {
        if let held = token {
            runner.end(held)
            token = nil
        }
    }
}

// MARK: - The process-wide watcher

/// Process-wide sleep-prevention watcher: a 5 s poll driving the keeper,
/// retained for the process lifetime so closing the main window does not
/// drop the assertion.
///
/// GLOBAL-STATE SEAM: the condition reads `viewModel.rows` — the FULL
/// library — never `visibleRows`. A filter that hides every downloading
/// torrent must not release the assertion; the filter-independence wiring
/// test fails if `refresh()` is rewired to `visibleRows`.
///
/// Worst-case assertion-start latency is ~6 s (the view model's ~1 s tick
/// lands the state, this controller's 5 s tick reads it); `start()`
/// evaluates synchronously once and AppSessionHolder wires it after the
/// library restore, so a relaunch holds immediately.
///
/// Test path: wired ONLY off the test path (`PreferencesHolder.isTestPath`)
/// — a hosted XCTest run launches the real app, so a test-driven torrent
/// must never mutate the test process's power-management state.
@MainActor
final class SleepPreventionController {

    static let pollInterval: TimeInterval = 5.0

    private let viewModel: TorrentListViewModel
    private let preferencesModel: PreferencesModel
    private let keeper: SleepAssertionKeeper

    private var pollTimer: Timer?

    /// Re-evaluates on every published preference change, so a mode flip
    /// takes effect immediately instead of waiting for a timer the gate
    /// may have cancelled. Cancelled by `detach()`.
    private var preferencesCancellable: AnyCancellable?

    /// Internal (not private) for the gate tests — observing the gate's
    /// decision, not timer timing.
    var isPolling: Bool { pollTimer != nil }

    /// Set by `detach()`: an in-flight timer Task scheduled before the
    /// invalidate must not resurrect the assertion. Reset by `start()`.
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

    /// Evaluates once synchronously first, so the assertion matches the
    /// library at wiring time (a relaunch with downloading torrents holds
    /// immediately, no poll gap). Idempotent.
    func start() {
        stop()
        isDetached = false
        // @Published fires willSet, so the sink must not read the model
        // synchronously — the Task hop lands the NEW value.
        preferencesCancellable = preferencesModel.$preferences
            .sink { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        refresh()
    }

    /// Stops the poll timer. Safe when not polling. Does NOT release the
    /// assertion (that is `detach()`'s job).
    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// Public for tests: they drive the evaluation directly and never
    /// assert on timer timing.
    func refresh() {
        guard !isDetached else { return }
        let rows = viewModel.rows
        let mode = preferencesModel.preferences.sleepPreventionMode
        keeper.update(
            condition: SleepPreventionCondition.holds(rows: rows, mode: mode),
            reason: Self.reasonText(for: mode))
        // Re-evaluated after every evaluation, so a mode flip to .never
        // that released a held assertion cancels the timer in the same
        // pass.
        updatePollGate()
    }

    /// The timer runs while the setting enables sleep prevention, OR while
    /// an assertion is still held (the release side — a held-then-.never
    /// library must converge to no-assertion + no-timer on its own).
    private func updatePollGate() {
        let mode = preferencesModel.preferences.sleepPreventionMode
        let shouldPoll = mode != .never || keeper.isHolding
        if shouldPoll {
            guard pollTimer == nil else { return }
            pollTimer = Timer.scheduledTimer(
                withTimeInterval: Self.pollInterval, repeats: true) {
                [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        } else {
            stop()
        }
    }

    /// Quit-path teardown: stops the poll, releases any held assertion
    /// (the SDK's "end activities that disable sleep" rule), and cancels
    /// the wake subscription so a detached controller is never woken
    /// again. Idempotent.
    func detach() {
        isDetached = true
        preferencesCancellable?.cancel()
        preferencesCancellable = nil
        stop()
        keeper.release()
    }

    /// Debugging-visible. `.never` never begins, so its string is never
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