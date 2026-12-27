// LittleTorrent — app layer: the preferences window (piece 5d).
//
// Boundary discipline (2a-Q1(a)): this lives in app/Sources/UI/ and must
// never name a bridge type — only EngineLibtorrent/ touches the bridge.
// It names only the preferences model/store, AppKit/SwiftUI platform
// APIs, and AppEnvironment's nil-safe Downloads resolution.
//
// Scope (breakdown-5.md §5d): the save-location section — a control
// choosing "Ask each time" vs "Save to folder" (the current path shown +
// a Choose… button opening a folder NSOpenPanel). Changes persist
// immediately through the shared PreferencesModel's owned-field mutation
// (`update(saveLocation:)` — merge-on-write, the single-source-of-truth
// resolution). Kept minimal: this is the requirement's preferences, not
// a settings framework.
//
// The licenses enhancement (2026-12-27) adds a FOURTH section (after
// save-location, sleep-prevention, default-handler):
// a "Licenses" button opening a sub-dialog (a .sheet — the house pattern
// the default-handler result sheet established; "sub-dialog" reads
// naturally as a sheet on the settings window) with the bundled
// licenses-full.txt in a big scrollable READONLY text view (Licenses.swift
// for the loading seam and the component-audit pointers; the sheet never
// claims licenses it could not load).
//
// The default-handler requirement (2026-12-26) adds a SECOND section:
// the "Default handler" controls — a button asking LaunchServices to
// make LittleTorrent the default for magnet: links and .torrent files,
// with a result sheet reporting what the system ACTUALLY did
// (DefaultHandlerRegistration — ask + read back + honest report; see
// that file's header for the platform research behind the design).
//
// The queue-management enhancement (2026-12-27) adds the "Torrent queue"
// section (placed after "Prevent sleep" — behavior settings group; the
// section order is Save location / Prevent sleep / Torrent queue /
// Default handler / Licenses): TWO independent controls (downloads /
// seeds), each an "Unlimited" toggle beside a stepper. The engine truth
// the UI states: changes apply IMMEDIATELY to the running session
// (libtorrent re-runs its queue manager on the settings change — the
// TorrentEngine.setQueueLimits doc carries the source citations), so the
// section says so rather than promising a restart. No AE exposure
// (not requested).
//
// The window binds to the process-wide SINGLE instance
// (PreferencesHolder.shared) — the same one the bootstrap and the GUI add
// rule (guiSaveFolder) use. Non-sandboxed per resolution 1: the panel's
// chosen URL is directly usable — NO security-scoped bookmarks.

import AppKit
import SwiftUI

// MARK: - Preferences window content

/// The Settings scene's content (standard ⌘,): the save-location section
/// bound to the shared preferences instance, the sleep-prevention section,
/// the torrent-queue section (queue-management enhancement), the
/// default-handler section (default-handler requirement), and the
/// licenses section (licenses enhancement — a sub-dialog sheet, no
/// persisted field: the licenses are static bundle content).
struct PreferencesView: View {
    var body: some View {
        // The shared instance. The Settings scene never opens on a test
        // path (the holder exists there too — over the ephemeral suite —
        // but nothing opens the window); the nil branch keeps the view
        // total for the holder-nil case (PreferencesHolder's doc).
        Group {
            if let holder = PreferencesHolder.shared {
                VStack(alignment: .leading, spacing: 24) {
                    SaveLocationSection(model: holder.model)
                    Divider()
                    SleepPreventionSection(model: holder.model)
                    Divider()
                    QueueLimitsSection(model: holder.model)
                    Divider()
                    DefaultHandlerSection()
                    Divider()
                    LicensesSection()
                }
            } else {
                Text("Preferences are unavailable in this run.")
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

// MARK: - Save-location section

/// The save-location controls: the mode picker ("Ask each time" vs "Save
/// to folder") and, in folder mode, the current path + a Choose… button.
/// Every change goes through `PreferencesModel.update(saveLocation:)` —
/// publish + persist immediately (the model's owned field; the toolbar's
/// filter/sort fields are never touched by this window).
private struct SaveLocationSection: View {
    @ObservedObject var model: PreferencesModel

    /// Radio-control proxy for the mode. `SaveLocation` carries a URL
    /// payload, so it cannot serve directly as a Picker tag — the picker
    /// binds to the mode and the binding translates to/from the payload.
    private enum Mode: Hashable {
        case ask
        case folder
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Save location")
                .font(.headline)
            Picker("Save new torrents to:", selection: modeBinding) {
                Text("Ask each time").tag(Mode.ask)
                Text("Save to folder").tag(Mode.folder)
            }
            .pickerStyle(.radioGroup)
            // The current path is shown (and re-choosable) only in folder
            // mode — under ask-each-time the GUI add path presents the
            // chooser per add (5c's guiSaveFolder), so there is no fixed
            // folder to display.
            if case let .folder(url) = model.preferences.saveLocation {
                HStack {
                    Text(url.path)
                        .truncationMode(.middle)
                        .lineLimit(1)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…") { chooseFolder() }
                }
            }
        }
    }

    /// Mode ↔ save-location translation. Selecting "Ask each time"
    /// persists `.askEachTime`; selecting "Save to folder" keeps the
    /// current folder, or lands on the F9 default (Downloads) when the
    /// user was on ask-each-time — refined with Choose….
    private var modeBinding: Binding<Mode> {
        Binding(
            get: {
                if case .folder = model.preferences.saveLocation { return .folder }
                return .ask
            },
            set: { mode in
                switch mode {
                case .ask:
                    model.update(saveLocation: .askEachTime)
                case .folder:
                    if case let .folder(url) = model.preferences.saveLocation {
                        model.update(saveLocation: .folder(url))
                    } else {
                        model.update(saveLocation: AppPreferences.defaultSaveLocation)
                    }
                }
            })
    }

    /// The folder chooser (resolution 1: non-sandboxed — the chosen URL is
    /// directly usable, no security-scoped bookmarks). Non-modal `begin`
    /// (5c's pattern — a modal panel stacked on the Settings window would
    /// fight the window's own modal session); the completion handler hops
    /// back to the main actor for the model update. Cancelling is a silent
    /// no-op (the user changed their mind).
    @MainActor
    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder for new torrents"
        // Start where the current folder is, else Downloads.
        if case let .folder(url) = model.preferences.saveLocation {
            panel.directoryURL = url
        } else if let downloads = AppEnvironment.resolveDownloadsDirectory() {
            panel.directoryURL = downloads
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task { @MainActor in
                model.update(saveLocation: .folder(url))
            }
        }
    }
}

// MARK: - Sleep-prevention section (enhancement, 2026-12-27)

/// The "Prevent sleep" combo: the requirement's three option strings,
/// verbatim (`SleepPreventionMode.menuLabel` — pinned string-for-string by
/// SleepPreventionTests). A MENU-style picker — the requirement says
/// "combobox". Every change goes through
/// `PreferencesModel.update(sleepPreventionMode:)` — the window's owned
/// field, merge-on-write (the toolbar's filter/sort fields and the list
/// view's column widths are never touched by this window).
///
/// What the setting DOES (SleepPrevention.swift): a process-wide watcher
/// holds an NSProcessInfo activity assertion — `[.background,
/// .idleSystemSleepDisabled]`, the minimum combination that keeps the
/// SYSTEM awake — while the selected condition holds over the FULL library
/// (display filters never affect it), with the main window closed included.
/// The DISPLAY may still sleep: the requirement asks to keep the computer
/// awake, not the screen (the SDK's separate idle-DISPLAY bit is
/// deliberately not set — see SystemSleepAssertionRunner's citation).
private struct SleepPreventionSection: View {
    @ObservedObject var model: PreferencesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Prevent sleep")
                .font(.headline)
            Picker("Prevent sleep:", selection: Binding(
                get: { model.preferences.sleepPreventionMode },
                set: { model.update(sleepPreventionMode: $0) })) {
                ForEach(SleepPreventionMode.allCases, id: \.self) { mode in
                    Text(mode.menuLabel).tag(mode)
                }
            }
            .pickerStyle(.menu)
            Text("While enabled, the computer stays awake per the selected "
                + "condition — even with the window closed. The display may "
                + "still sleep.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Torrent-queue section (2026-12-27 queue-management enhancement)

/// The "Torrent queue" controls: TWO INDEPENDENT limits (the requirement's
/// example — "10 downloading and 1 seeding, or vice versa" — only makes
/// sense if the controls are independent), one row each:
///  - an "Unlimited" toggle — the requirement's "nice way to represent
///    'unlimited'": the engine's true semantics (libtorrent's documented
///    -1 sentinel, settings_pack.hpp @ 87b77c0:1403), not a clamped
///    stand-in; unlimited is checked by DEFAULT for seeds and unchecked
///    (3) for downloads — the documented defaults in AppPreferences
///    .queueLimits (the one place they live);
///  - a stepper (1...QueueLimitPolicy.maximum), shown only when Unlimited
///    is OFF.
///
/// Every change goes through BOTH halves of the apply path:
///  1. `PreferencesModel.update(queueLimits:)` — the window's owned field,
///     merge-on-write (persisted immediately, other holders untouched);
///  2. `AppSessionHolder.applyQueueLimits(_:)` — the LIVE session applies
///     the new limits at once (libtorrent re-runs its queue manager on the
///     settings change — the engine's `setQueueLimits` doc carries the
///     source citations). The caption states this truth; no restart is
///     involved. If the session is not up (bootstrap failed), the apply is
///     a no-op and the persisted value applies at the next launch
///     (AppSessionHolder.applyQueueLimits' doc).
///
/// Turning Unlimited OFF lands the stepper on the field's documented
/// default when one exists (downloads: 3, via `AppPreferences()` — the
/// single-source default) and otherwise on the policy minimum (seeds'
/// documented default IS unlimited, so there is no numeric default to
/// land on).
private struct QueueLimitsSection: View {
    @ObservedObject var model: PreferencesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Torrent queue")
                .font(.headline)
            limitRow(
                title: "Simultaneous downloads:",
                limits: model.preferences.queueLimits,
                isDownloads: true)
            limitRow(
                title: "Simultaneous seeds:",
                limits: model.preferences.queueLimits,
                isDownloads: false)
            Text("Limits apply to torrents the app queues automatically. "
                + "A torrent you pause or stop never counts against a "
                + "limit; queued torrents wait for a free slot and start "
                + "on their own. Changes apply immediately — no restart.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    /// One limit's row: label, Unlimited toggle, and (only when the limit
    /// is numeric) the stepper.
    private func limitRow(title: String, limits: QueueLimits, isDownloads: Bool) -> some View {
        let unlimited = isDownloads ? limits.maxActiveDownloads == nil
                                    : limits.maxActiveSeeds == nil
        return HStack(spacing: 12) {
            Text(title)
            Toggle("Unlimited", isOn: Binding(
                get: { unlimited },
                set: { setUnlimited(isDownloads: isDownloads, $0) }))
            if !unlimited {
                Stepper(value: Binding(
                    get: { numericValue(isDownloads: isDownloads, limits: limits) },
                    set: { setNumeric(isDownloads: isDownloads, $0) }),
                        in: QueueLimitPolicy.minimum...QueueLimitPolicy.maximum) {
                    Text("\(numericValue(isDownloads: isDownloads, limits: limits))")
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
            }
            Spacer()
        }
    }

    /// The stepper's displayed value for a limit: the persisted numeric
    /// value, else the documented default when one exists (downloads),
    /// else the policy minimum (seeds — its default IS unlimited).
    private func numericValue(isDownloads: Bool, limits: QueueLimits) -> Int {
        let current = isDownloads ? limits.maxActiveDownloads : limits.maxActiveSeeds
        if let current { return current }
        let documented = isDownloads
            ? AppPreferences().queueLimits.maxActiveDownloads
            : AppPreferences().queueLimits.maxActiveSeeds
        return documented ?? QueueLimitPolicy.minimum
    }

    // MARK: Apply path (persist + live-apply, both halves)

    private func setUnlimited(isDownloads: Bool, _ unlimited: Bool) {
        var newLimits = model.preferences.queueLimits
        if isDownloads {
            newLimits.maxActiveDownloads = unlimited ? nil : numericValue(
                isDownloads: true, limits: newLimits)
        } else {
            newLimits.maxActiveSeeds = unlimited ? nil : numericValue(
                isDownloads: false, limits: newLimits)
        }
        apply(newLimits)
    }

    private func setNumeric(isDownloads: Bool, _ value: Int) {
        // Clamp on write — the stepper's range already bounds it; this is
        // the belt-and-braces for any other producer (the load path
        // sanitizes independently, QueueLimitPolicy).
        let clamped = min(max(value, QueueLimitPolicy.minimum), QueueLimitPolicy.maximum)
        var newLimits = model.preferences.queueLimits
        if isDownloads {
            newLimits.maxActiveDownloads = clamped
        } else {
            newLimits.maxActiveSeeds = clamped
        }
        apply(newLimits)
    }

    /// The section's single apply point: persist through the owned-field
    /// mutation, then hand the SAME value to the live session.
    private func apply(_ newLimits: QueueLimits) {
        model.update(queueLimits: newLimits)
        Task { @MainActor in
            await AppSessionHolder.shared.applyQueueLimits(newLimits)
        }
    }
}

// MARK: - Default-handler section (default-handler requirement)

/// The "Default handler" controls: one button asking LaunchServices to
/// make LittleTorrent the default for magnet: links and .torrent files,
/// and a result sheet reporting what the system ACTUALLY did per kind
/// (DefaultHandlerRegistration's ask + read-back report — the button
/// never claims a registration the read-back does not confirm).
///
/// Why a button and not an automatic thing: the app's Info.plist
/// declarations (project.yml) already make it a CANDIDATE for both
/// kinds at every launch; the button is the sanctioned ask-the-system
/// step (the macOS 12+ NSWorkspace setters — see
/// DefaultHandlerRegistration.swift's header for the platform research).
private struct DefaultHandlerSection: View {
    /// The latest report, or nil (nothing invoked yet). Drives the sheet.
    @State private var report: DefaultHandlerReport?
    /// Guards against double invocation while a report is in flight (the
    /// set-calls may defer until an asynchronous user-consent prompt —
    /// the SDK's documented behavior).
    @State private var isRegistering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Default handler")
                .font(.headline)
            Text("Open magnet links and .torrent files with LittleTorrent "
                + "by default. macOS decides the default handler; this asks "
                + "the system and reports what it actually set.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Button("Register as Default Handler…") {
                isRegistering = true
                Task { @MainActor in
                    let result = await DefaultHandlerRegistration.register()
                    report = result
                    isRegistering = false
                }
            }
            .disabled(isRegistering)
        }
        // The result sheet: the honest per-kind report plus the manual
        // route when the system kept its own choice.
        .sheet(item: $report) { report in
            DefaultHandlerReportSheet(report: report)
        }
    }
}

/// The registration result sheet: one line per item kind (magnet links /
/// .torrent files), then — when LittleTorrent is not (yet) the default
/// for a kind — the manual fallback route, stated honestly.
private struct DefaultHandlerReportSheet: View {
    let report: DefaultHandlerReport

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(report.isFullyDefault
                ? "LittleTorrent is now the default"
                : "Registration result")
                .font(.headline)
            outcomeLine(
                title: "Magnet links",
                outcome: report.magnet)
            outcomeLine(
                title: ".torrent files",
                outcome: report.torrentFile)
            if !report.isFullyDefault {
                // The honest guidance for the kinds that did NOT land:
                // macOS leaves the final choice to the user, and Finder's
                // Get Info → Open with → Change All is the supported
                // route for document types. (URL schemes have no
                // per-scheme Get Info UI — the system picks among
                // declared candidates; the app declares Owner rank.)
                Text("macOS leaves the default choice to you. To set it "
                    + "manually: find LittleTorrent in Finder, choose "
                    + "File → Get Info, then pick LittleTorrent under "
                    + "“Open with:” and click “Change All…” for .torrent "
                    + "files. For magnet links, macOS opens them with the "
                    + "app you last chose (LittleTorrent declares itself "
                    + "as a candidate).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    /// One kind's outcome line: the kind's name, then what the system
    /// says (the read-back — never the set-call's silence).
    private func outcomeLine(
        title: String,
        outcome: DefaultHandlerOutcome
    ) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(title + ":")
                .fontWeight(.medium)
            Text(text(for: outcome))
                .foregroundStyle(.secondary)
            Spacer()
        }
    }

    /// The outcome's rendered text. The OUTCOME itself is produced by
    /// the unit-tested classification (DefaultHandlerRegistration
    /// .classify — pinned in DefaultHandlerRegistrationTests); this
    /// rendering is presentation and is deliberately not unit-tested.
    private func text(for outcome: DefaultHandlerOutcome) -> String {
        switch outcome {
        case .isDefault:
            return "LittleTorrent is the default handler."
        case .handledBy(let app):
            return "The system kept \(app) as the default."
        case .noHandler:
            return "The system has no default handler for this kind yet."
        case .failed(let message):
            return "The request failed: \(message)"
        }
    }
}

// MARK: - Licenses section (licenses enhancement, 2026-12-27)

/// The "Licenses" controls: one button opening the licenses sub-dialog
/// (a .sheet — the house pattern the default-handler result sheet
/// established; a separate Window scene would be the Properties-style
/// vehicle, which "sub-dialog" does not read as). NO new persisted field:
/// the licenses are static bundle content (Licenses.swift), so this
/// section adds nothing to the merge-on-write preferences discipline.
private struct LicensesSection: View {
    /// Drives the sub-dialog sheet.
    @State private var showsLicenses = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Licenses")
                .font(.headline)
            Text("LittleTorrent's MIT license, plus the licenses of the "
                + "included components (libtorrent, try_signal, Boost).")
                .font(.callout)
                .foregroundStyle(.secondary)
            Button("View Licenses…") {
                showsLicenses = true
            }
        }
        // The sub-dialog: big scrollable READONLY text of the bundled
        // licenses-full.txt (or an honest "unavailable" message — never
        // an empty view claiming to be the licenses).
        .sheet(isPresented: $showsLicenses) {
            LicensesSheet()
        }
    }
}

/// The licenses sub-dialog content. READONLY rendering: ScrollView + Text
/// — NOT TextEditor (an editor; making it readonly needs NSTextView
/// introspection). `.textSelection(.enabled)` makes the text selectable
/// (a plus, trivial on macOS 27) while keeping it uneditable. The text is
/// loaded ONCE at appear through the tested seam (LicensesText.bundledText);
/// a nil load (missing/unreadable bundle resource) renders the honest
/// failure message instead of an empty license view.
private struct LicensesSheet: View {
    /// The loaded text, or nil (load failed / resource missing). Loaded
    /// in `.task` (once, off the render path); the sheet shows a neutral
    /// "Loading…" state only until the load resolves — it never shows an
    /// empty view AS the licenses.
    @State private var text: String?
    @State private var hasLoaded = false

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Licenses")
                .font(.headline)
            Group {
                if let text {
                    // Big scrollable readonly text view: the full bundled
                    // licenses (ours + components), selectable.
                    ScrollView {
                        Text(verbatim: text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minWidth: 560, idealWidth: 640,
                           minHeight: 420, idealHeight: 520)
                } else if hasLoaded {
                    // HONEST FAILURE: the resource is missing or unreadable.
                    Text("The license text could not be loaded "
                        + "(licenses-full.txt is missing from the app "
                        + "bundle).")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Loading…")
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .task {
            // Load exactly once, through the tested seam.
            text = LicensesText.bundledText()
            hasLoaded = true
        }
    }
}
