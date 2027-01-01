// LittleTorrent — app layer: the preferences window. UI code here must
// never name a bridge type.
//
// Sections: Save location / Prevent sleep / Dock overlay / Torrent
// queue / Default handler / Licenses. Changes persist immediately
// through the shared PreferencesModel's owned-field mutations
// (merge-on-write). Queue
// changes apply to the running session immediately (libtorrent re-runs
// its queue manager on the settings change) — no restart.
//
// The window binds to the process-wide single instance
// (PreferencesHolder.shared). Non-sandboxed: the panel's chosen URL is
// directly usable — no security-scoped bookmarks.

import AppKit
import SwiftUI

// MARK: - Preferences window content

struct PreferencesView: View {
    var body: some View {
        // The nil branch keeps the view total for the holder-nil case.
        Group {
            if let holder = PreferencesHolder.shared {
                VStack(alignment: .leading, spacing: 24) {
                    SaveLocationSection(model: holder.model)
                    Divider()
                    SleepPreventionSection(model: holder.model)
                    Divider()
                    DockOverlaySection(model: holder.model)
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

private struct SaveLocationSection: View {
    @ObservedObject var model: PreferencesModel

    /// `SaveLocation` carries a URL payload, so it cannot serve directly
    /// as a Picker tag — this proxy translates to/from it.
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
            // No fixed folder to display under ask-each-time.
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

    /// Selecting "Save to folder" keeps the current folder, or lands on
    /// the default (Downloads) when the user was on ask-each-time.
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

    /// Non-modal `begin` — a modal panel stacked on the Settings window
    /// would fight the window's own modal session. Cancelling is a silent
    /// no-op.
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

// MARK: - Sleep-prevention section

/// The setting keeps the COMPUTER awake, not the screen — the SDK's
/// separate idle-display bit is deliberately not set (see
/// SystemSleepAssertionRunner).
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

// MARK: - Dock-overlay section

/// The badge controller subscribes to the published preference, so a
/// flip applies immediately — no restart.
private struct DockOverlaySection: View {
    @ObservedObject var model: PreferencesModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Dock icon overlay")
                .font(.headline)
            Toggle("Show transfer speeds over the dock icon", isOn: Binding(
                get: { model.preferences.showDockOverlay },
                set: { model.update(showDockOverlay: $0) }))
            Text("Shows the global download/upload speeds over the dock "
                + "icon while any transfer is running — even with the "
                + "window closed.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Torrent-queue section

/// Two independent limits, each an "Unlimited" toggle beside a stepper
/// (shown only when Unlimited is off). Every change goes through BOTH
/// halves of the apply path: `PreferencesModel.update(queueLimits:)`
/// (persist) and `AppSessionHolder.applyQueueLimits(_:)` (live session —
/// no restart). If the session is not up, the apply is a no-op and the
/// persisted value applies at the next launch.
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

    /// The persisted numeric value, else the documented default when one
    /// exists, else the policy minimum (seeds' default IS unlimited).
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
        // Belt-and-braces for any producer other than the stepper (the
        // load path sanitizes independently).
        let clamped = min(max(value, QueueLimitPolicy.minimum), QueueLimitPolicy.maximum)
        var newLimits = model.preferences.queueLimits
        if isDownloads {
            newLimits.maxActiveDownloads = clamped
        } else {
            newLimits.maxActiveSeeds = clamped
        }
        apply(newLimits)
    }

    private func apply(_ newLimits: QueueLimits) {
        model.update(queueLimits: newLimits)
        Task { @MainActor in
            await AppSessionHolder.shared.applyQueueLimits(newLimits)
        }
    }
}

// MARK: - Default-handler section

/// A button asking LaunchServices to make LittleTorrent the default; the
/// Info.plist declarations already make the app a candidate at every
/// launch — the button is the sanctioned ask-the-system step (see
/// DefaultHandlerRegistration.swift's header).
private struct DefaultHandlerSection: View {
    /// Drives the sheet.
    @State private var report: DefaultHandlerReport?
    /// Guards double invocation while a report is in flight — the
    /// set-calls may defer until an asynchronous user-consent prompt.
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
        .sheet(item: $report) { report in
            DefaultHandlerReportSheet(report: report)
        }
    }
}

/// The registration result sheet: one line per item kind, then the
/// manual fallback route when LittleTorrent is not (yet) the default.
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
                // Get Info → Open with → Change All is the supported
                // route for document types; URL schemes have no
                // per-scheme Get Info UI (the system picks among
                // declared candidates; the app declares Owner rank).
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

    /// Presentation only — deliberately not unit-tested (the outcome is
    /// produced by the unit-tested classification).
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

// MARK: - Licenses section

/// No persisted field: the licenses are static bundle content
/// (Licenses.swift).
private struct LicensesSection: View {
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
        .sheet(isPresented: $showsLicenses) {
            LicensesSheet()
        }
    }
}

/// READONLY rendering: ScrollView + Text — NOT TextEditor (an editor;
/// making it readonly needs NSTextView introspection).
/// `.textSelection(.enabled)` keeps the text selectable but uneditable.
private struct LicensesSheet: View {
    /// The sheet shows "Loading…" only until the load resolves — never an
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
                    ScrollView {
                        Text(verbatim: text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minWidth: 560, idealWidth: 640,
                           minHeight: 420, idealHeight: 520)
                } else if hasLoaded {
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
            text = LicensesText.bundledText()
            hasLoaded = true
        }
    }
}
