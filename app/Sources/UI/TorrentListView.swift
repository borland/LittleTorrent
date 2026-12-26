// LittleTorrent — app layer: SwiftUI views (piece 3e).
//
// Boundary discipline (2a-Q1(a)): this lives in app/Sources/UI/ and must
// never name a bridge type — only EngineLibtorrent/ touches the bridge. It
// names only the view model, the frozen Engine value types, and SwiftUI /
// AppKit platform APIs. The engine is consumed strictly as `any TorrentEngine`
// via AppEnvironment — no concrete engine type is named here.
//
// These views are THIN over the view model (breakdown-3.md §3e): no logic
// beyond binding and display. All behavior (add/remove/start/stop semantics,
// refresh, event wake-ups) was proven headlessly in pieces 3b–3d through the
// LT_SELFTEST harness; this file only wires the UI to those methods.
//
// Rows show the torrent NAME (displayName, with the metadata fallback), a
// progress BAR (ProgressView — piece 5c's requirement) and the progress
// TEXT NUMBER (progressText) as the readout beside it (the verified 3c
// formatter is NOT discarded — the bar is the requirement, the number is
// the readout). The column-headers requirement adds a sticky Name | Status
// | Progress header above the list (widths shared with the rows via
// `TorrentListColumns`) and a per-row caption line with the download/upload
// speeds and the connected peer/seed counts (formatters: RowPresentation).
// The List iterates the view model's derived `visibleRows`
// (5b's filter/sort pipeline — `rows` stays raw add-order for the AE
// surface, resolution 7); toolbar controls bind name/status/sort through
// the 5b setters, and dropped `.torrent` files route through the same GUI
// add rule as the toolbar menu (piece 5c).

import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - GUI entry

/// GUI entry point: a THIN observer of the process-wide app session
/// (`AppSessionHolder.shared` — improvement 1). The composition root's
/// bootstrap lives in the holder, NOT in this view: `@State` is window-
/// scoped, so the pre-fix version lost the view model (and re-bootstrapped
/// a fresh, blank session) whenever the main window was closed and reopened
/// from the dock. Now the window only observes the holder's published state
/// and asks for bootstrap at most once (`startBootstrapIfNeeded`):
///
///  - Closing the main window tears down only the view — the holder retains
///    the view model and the running engine, so downloads continue.
///  - Re-opening the window (dock icon / ⌘N) re-observes the SAME state —
///    torrents, progress, filter/sort — because bootstrap is idempotent.
///
/// While bootstrapping a plain text placeholder is shown — it deliberately
/// stays plain text (piece 5c's progress bars are per-row download
/// indicators, not a startup one). A bootstrap failure is shown as text,
/// never a crash.
struct TorrentListContainerView: View {
    /// The process-wide session state (view model / startup error) this
    /// window renders.
    @ObservedObject private var session = AppSessionHolder.shared

    var body: some View {
        Group {
            if let viewModel = session.viewModel {
                TorrentListView(viewModel: viewModel)
            } else if let startupError = session.startupError {
                Text(startupError)
                    .padding()
            } else {
                Text("Starting…")
            }
        }
        .frame(minWidth: 480, minHeight: 320)
        // Bootstrap at most once process-wide; a reopened window joins the
        // in-flight (or already completed) bootstrap instead of starting a
        // second session. The session start never blocks the main thread.
        .task { await AppSessionHolder.shared.startBootstrapIfNeeded() }
    }
}

// MARK: - Column layout (column-headers requirement)

/// The column metrics shared EXACTLY by `TorrentListHeaderView` and
/// `TorrentRowView`, so the sticky header's labels line up with the row
/// columns below it. ONE source of truth for the widths — a header that
/// drifted from the row layout would mislabel every column.
///
/// Width rationale (window minWidth is 480): the three requirement columns
/// are Name (flexible, truncating), Status (96 pt, truncating — the longest
/// label "Checking resume data" exceeds any reasonable fixed width, so tail
/// truncation is the honest compromise) and Progress (80 pt bar + 48 pt
/// monospaced % text). The speeds and peer/seed counts live in a SECOND
/// caption line inside each row (see `TorrentRowView`) rather than extra
/// columns: the requirement names exactly three columns, and a caption line
/// keeps the row readable at 480 pt (fixed widths there total ~330 pt,
/// leaving ~130+ pt for the name — additional fixed columns would squeeze
/// the name to near nothing at the minimum width).
///
/// Horizontal breathing room is `contentHorizontalPadding`, applied BOTH to
/// the header band (directly) and to the rows (via `listRowInsets`), so the
/// header labels sit over their columns BY CONSTRUCTION — the alignment no
/// longer depends on an unmeasurable platform-default row inset (the pre-fix
/// design's `headerHorizontalPadding` knob guessed at that inset and the
/// header rendered flush at x=0; see the UI-glitch fix, 2026-12-26).
private enum TorrentListColumns {
    /// HStack spacing between columns, shared by header and rows.
    static let spacing: CGFloat = 8
    /// Status column width (pt).
    static let statusWidth: CGFloat = 96
    /// Progress bar width (pt) inside the Progress column.
    static let progressBarWidth: CGFloat = 80
    /// Progress % text width (pt) inside the Progress column — fits
    /// "100.0%" in monospaced digits with margin.
    static let progressTextWidth: CGFloat = 48
    /// Spacing between the bar and the % text inside the Progress column.
    static let progressInnerSpacing: CGFloat = 4
    /// The Progress column's total width (bar + inner spacing + text).
    static var progressColumnWidth: CGFloat {
        progressBarWidth + progressInnerSpacing + progressTextWidth
    }
    /// Horizontal padding shared by the header band and the list rows (see
    /// the type doc): the header pads itself by it, the rows carry it via
    /// `listRowInsets` — ONE value keeps the labels over their columns.
    static let contentHorizontalPadding: CGFloat = 12
    /// Horizontal spacing between the caption-line items (speeds, peers)
    /// inside a row.
    static let captionSpacing: CGFloat = 12
}

// MARK: - Torrent list

/// The torrent list: one row per torrent (name + progress bar + progress
/// text), a sticky COLUMN HEADER above the list (column-headers
/// requirement: Name | Status | Progress — `TorrentListHeaderView`, widths
/// shared with the rows via `TorrentListColumns`), toolbar filter/sort
/// controls bound through the 5b setters (piece 5c), a toolbar "+" add menu
/// (decision 3), a toolbar/context-menu Properties invocation (Properties
/// requirement — exactly-one-selected rule, `PropertiesEnablement`),
/// `.torrent` drag-and-drop (piece 5c), and a per-row context
/// menu (decision 4).
/// The List iterates `viewModel.visibleRows` — the DERIVED, filtered and
/// sorted display list (resolution 7: `rows` itself stays raw add-order
/// for the AE `list`/`count` surface).
///
/// Improvement 2 (multi-selection): the List carries the view model's
/// `selection` binding, so rows are selectable with the platform's standard
/// multi-select interactions (click, cmd-click, shift-click, cmd-A). The
/// context-menu actions are SELECTION-AWARE in the standard Mac way
/// (`targetRows(for:)`): invoked on a row that is part of the current
/// selection, they apply to the WHOLE selection (visible rows only —
/// filter-hidden selected torrents are excluded); invoked on an unselected
/// row, they apply to just that row. Enablement is any-target: the action
/// is available when at least one target row supports it (a bulk Start on a
/// mixed selection also touches the already-active rows — the engine's
/// resume/stop/pause are idempotent no-ops there, and filtering targets per
/// row would make the menu's meaning depend on invisible state).
struct TorrentListView: View {
    @ObservedObject var viewModel: TorrentListViewModel

    /// Drives the throwaway magnet-link sheet (step 5 owns its polish).
    @State private var showsMagnetSheet = false
    /// Last action failure's message, shown in an alert; nil when there is
    /// nothing to show.
    @State private var actionError: String?
    /// Opens the Properties sub-window (Properties requirement) — the
    /// platform scene action; the target torrent is set on the holder FIRST
    /// (see `openProperties(for:)`).
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // Column-header band: an explicit VStack ABOVE the List — NOT
        // `.safeAreaInset(edge: .top)` as before (UI-glitch fix,
        // 2026-12-26 / lt-glitch-1.png): the safe-area-inset composition
        // misplaced the header on the user's macOS build — the header text
        // rendered across a full-width hairline at the top of the
        // list/toolbar boundary (the "line through the text") and the band
        // crowded the toolbar. Explicit stacking is deterministic: the
        // header + Divider lay out below the window toolbar, the List stays
        // the scrolling surface (its selection / context-menu / drop /
        // toolbar wiring untouched) and the header never scrolls away.
        VStack(spacing: 0) {
            TorrentListHeaderView()
            Divider()
            torrentList
        }
        .sheet(isPresented: $showsMagnetSheet) {
            MagnetLinkSheet { link in
                addMagnetGUI(link)
            }
        }
        .alert(
            actionError ?? "LittleTorrent",
            isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )
        ) {
            Button("OK") { actionError = nil }
        }
    }

    /// The torrent List itself: Piece 5c — it iterates the view model's
    /// derived `visibleRows` (always fresh — the three @Published
    /// filter/sort properties drive re-renders). NEVER `rows` here: `rows`
    /// stays raw add-order so the AE surface is unaffected by the display
    /// filters (resolution 7).
    /// Improvement 2: the selection binding makes rows selectable
    /// (multi-select included) and routes selection changes to the view
    /// model, which prunes the set to surviving rows itself.
    private var torrentList: some View {
        List(viewModel.visibleRows, selection: selectionBinding) { row in
            TorrentRowView(row: row)
                .contextMenu {
                    // The action targets: the whole selection when this row
                    // is part of it, else just this row (standard Mac
                    // context-menu semantics — see the type doc).
                    let targets = targetRows(for: row)
                    // The Properties target (Properties requirement): the
                    // EXACTLY-ONE rule (PropertiesEnablement) over the same
                    // selection-aware targets — the requirement's wording is
                    // "When one torrent is selected", so a bulk selection
                    // disables it (the window shows ONE torrent) and an
                    // unselected row right-click enables it (that row alone).
                    let propertiesTarget = PropertiesEnablement.targetID(targets)
                    // Enablement binds to the TorrentRow extension's derived
                    // properties (RowPresentation.swift) — never re-derived
                    // here. They are all false while a row's state is nil.
                    // Any-target: the action is enabled when at least one
                    // target supports it.
                    Button("Start") {
                        perform { try await viewModel.start(ids: targets.map(\.id)) }
                    }
                    .disabled(!targets.contains { $0.startEnabled })
                    Button("Pause") {
                        perform { try await viewModel.pause(ids: targets.map(\.id)) }
                    }
                    .disabled(!targets.contains { $0.pauseEnabled })
                    Button("Stop") {
                        perform { try await viewModel.stop(ids: targets.map(\.id)) }
                    }
                    .disabled(!targets.contains { $0.stopEnabled })
                    // Properties (Properties requirement): grouped with the
                    // non-destructive actions, above the Divider that
                    // separates removal. No ellipsis — it shows a window, it
                    // does not ask for input.
                    Button("Properties") {
                        if let propertiesTarget {
                            openProperties(for: propertiesTarget)
                        }
                    }
                    .disabled(propertiesTarget == nil)
                    Divider()
                    Button("Remove") {
                        perform {
                            try await viewModel.remove(
                                ids: targets.map(\.id), deleteFiles: false)
                        }
                    }
                    Button("Remove & Delete Files") {
                        perform {
                            try await viewModel.remove(
                                ids: targets.map(\.id), deleteFiles: true)
                        }
                    }
                }
        }
        // Piece 5c: drag-and-drop of `.torrent` files (3e's recorded
        // unbuilt alternative). Non-`.torrent` drops are ignored silently —
        // never a crash. Each handled file routes through the SAME add rule
        // as the toolbar menu (guiSaveFolder).
        .dropDestination(for: URL.self) { droppedURLs, _ in
            let torrentURLs = droppedURLs.filter { isTorrentFile($0) }
            guard !torrentURLs.isEmpty else { return false }
            // The action closure is nonisolated; all view-model work and
            // panel presentation hop back to the main actor.
            Task { @MainActor in
                await handleDroppedTorrents(torrentURLs)
            }
            return true
        }
        .toolbar {
            // Piece 5c filter/sort controls — thin bindings through the 5b
            // setters (setNameFilter/setStatusFilter/setRowSort publish AND
            // write through; never property assignment). A toolbar TextField
            // rather than `.searchable`: the window has no navigation
            // container, so `.searchable` would not render (executor's
            // latitude — breakdown-5.md §5c). The textbox carries NO explicit
            // placement, so it joins the automatic (trailing) block of
            // controls — declared first here, it renders immediately BEFORE
            // the all/active/downloading status combo (improvements: right
            // block of controls).
            ToolbarItem {
                TextField("Filter by name", text: nameFilterBinding)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 170)
            }
            ToolbarItem {
                Picker("Status", selection: statusFilterBinding) {
                    Text("All").tag(TorrentStatusFilter.all)
                    Text("Active").tag(TorrentStatusFilter.active)
                    Text("Downloading").tag(TorrentStatusFilter.downloading)
                    Text("Seeding").tag(TorrentStatusFilter.seeding)
                    Text("Paused").tag(TorrentStatusFilter.paused)
                    Text("Queued").tag(TorrentStatusFilter.queued)
                    Text("Checking").tag(TorrentStatusFilter.checking)
                    Text("Fetching metadata").tag(TorrentStatusFilter.fetchingMetadata)
                }
            }
            ToolbarItem {
                Picker("Sort", selection: rowSortBinding) {
                    // Labels come from RowSort.menuLabel (AppPreferences.swift):
                    // `.none` renders as "Added Order" — the explanatory rename
                    // of the old "Add order" label (the mode keeps rows in add
                    // order; the old name read like a no-op).
                    Text(RowSort.none.menuLabel).tag(RowSort.none)
                    Text(RowSort.name.menuLabel).tag(RowSort.name)
                    Text(RowSort.progress.menuLabel).tag(RowSort.progress)
                    Text(RowSort.state.menuLabel).tag(RowSort.state)
                }
            }
            // The "+" menu (decision 3). Wrapped in a ToolbarItem: a bare
            // Menu only compiled in `.toolbar` via the disfavored View
            // overload when it was the SOLE item; in a multi-item builder
            // the TupleContent must be ToolbarContent, which a bare Menu is
            // not. `.automatic` keeps its previous default placement.
            ToolbarItem {
                Menu {
                    Button("Add Torrent File…") { addTorrentFiles() }
                    Button("Add Magnet Link…") { showsMagnetSheet = true }
                } label: {
                    Image(systemName: "plus")
                }
            }
            // Properties (Properties requirement): declared LAST, so it
            // renders at the rightmost end of the automatic trailing block
            // (declaration order = visual order — the same rule the filter
            // textbox's comment above records). CROWDING NOTE: the trailing
            // block now packs 5 items against the 480 pt minWidth — at the
            // minimum width macOS may collapse items into its own ⋯
            // overflow (the platform's behavior, pre-existing-adjacent; the
            // columns-headers requirement recorded the same observation at
            // 4 items). Enabled only when exactly ONE torrent is selected
            // (PropertiesEnablement — the requirement's wording), applied to
            // the VISIBLE selection so the button never addresses a
            // filter-hidden torrent.
            ToolbarItem {
                Button {
                    if let target = toolbarPropertiesTarget {
                        openProperties(for: target)
                    }
                } label: {
                    Label("Properties", systemImage: "info.circle")
                }
                .disabled(toolbarPropertiesTarget == nil)
            }
        }
        // Rows carry the SAME horizontal padding as the header band
        // (`TorrentListColumns.contentHorizontalPadding`) so the header
        // labels sit exactly over their columns — the row insets are owned
        // explicitly here instead of guessed from platform defaults.
        .listRowInsets(EdgeInsets(
            top: 2,
            leading: TorrentListColumns.contentHorizontalPadding,
            bottom: 2,
            trailing: TorrentListColumns.contentHorizontalPadding))
    }

    /// Runs a view-model operation and surfaces a failure as the alert.
    /// Success needs no view-side handling: the view model mutates `rows`
    /// on the main actor and the List re-renders.
    private func perform(_ operation: @escaping () async throws -> Void) {
        Task {
            do {
                try await operation()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    // MARK: Selection (improvement 2)

    /// Binding for the List's selection: reads the view model's published
    /// `selection` and routes platform selection changes (click, cmd-click,
    /// shift-click, cmd-A) through `setSelection(_:)` — same binding-over-
    /// setter discipline as the filter/sort controls below (never direct
    /// property assignment).
    private var selectionBinding: Binding<Set<TorrentRow.ID>> {
        Binding(get: { viewModel.selection },
                set: { viewModel.setSelection($0) })
    }

    /// The rows a context-menu action on `row` applies to: the WHOLE
    /// selection, in visible order, when `row` is part of it — else just
    /// `row`. This is the standard Mac context-menu contract (Finder,
    /// Mail): right-clicking inside a multi-selection acts on the
    /// selection; right-clicking an unselected row acts on that row alone.
    /// Ordered by `visibleRows` (not Set iteration order) so a bulk
    /// action's per-torrent effects are deterministic. Selected rows
    /// currently HIDDEN by the filter/sort are excluded — an action never
    /// addresses torrents the user cannot see (the selection keeps them
    /// until they resurface or vanish; see the view model's pruning).
    private func targetRows(for row: TorrentRow) -> [TorrentRow] {
        guard viewModel.selection.contains(row.id) else { return [row] }
        return viewModel.visibleRows.filter { viewModel.selection.contains($0.id) }
    }

    // MARK: Properties invocation (Properties requirement)

    /// The toolbar's Properties target: the EXACTLY-ONE rule
    /// (PropertiesEnablement) applied to the VISIBLE selection — the same
    /// "never address a filter-hidden torrent" discipline `targetRows(for:)`
    /// documents for the context menu. nil (button disabled) for 0 or 2+
    /// visible selected torrents.
    private var toolbarPropertiesTarget: TorrentID? {
        PropertiesEnablement.targetID(
            viewModel.visibleRows.filter { viewModel.selection.contains($0.id) })
    }

    /// Opens (or re-fronts) the Properties sub-window for `id`: sets the
    /// process-wide target FIRST — the window's content follows it, and a
    /// re-invocation for the same torrent re-fronts the open window instead
    /// of duplicating it — then asks SwiftUI to open the scene. The window
    /// mechanics (single Window scene, why) are documented in
    /// TorrentPropertiesView.swift's header.
    private func openProperties(for id: TorrentID) {
        AppSessionHolder.shared.setPropertiesTarget(id)
        openWindow(id: TorrentPropertiesScene.id)
    }

    // MARK: Filter/sort control bindings (piece 5c)

    /// Bindings for the toolbar controls. The setters are the 5b methods —
    /// they publish AND write through to the injected PreferencesStore
    /// (nil in 5c: the bootstrap wires the store in 5d, so in 5c these only
    /// publish — visibleRows updates; persistence is 5d's, a clean split,
    /// not a defect). NEVER assign the view model's properties directly.
    private var nameFilterBinding: Binding<String> {
        Binding(get: { viewModel.nameFilter },
                set: { viewModel.setNameFilter($0) })
    }

    private var statusFilterBinding: Binding<TorrentStatusFilter> {
        Binding(get: { viewModel.statusFilter },
                set: { viewModel.setStatusFilter($0) })
    }

    private var rowSortBinding: Binding<RowSort> {
        Binding(get: { viewModel.rowSort },
                set: { viewModel.setRowSort($0) })
    }

    // MARK: GUI add rule — save location (piece 5c)

    /// The save folder for a GUI add — the SHARED rule
    /// (`GuiSaveFolderRule`, GuiSaveFolder.swift: extracted here for the
    /// default-handler requirement's open-item router so the list view's
    /// three GUI add paths and the LaunchServices open path consume ONE
    /// rule, not two drifting copies). The rule and its provenance
    /// (breakdown-5.md resolution 3, piece 5d's holder read, the AE
    /// path's deliberate exclusion) are documented there.
    @MainActor
    private func guiSaveFolder() async -> URL? {
        await GuiSaveFolderRule.resolve()
    }

    /// Handles dropped URLs that passed the `.torrent` check: the same add
    /// rule as the toolbar menu (`guiSaveFolder`), the same error
    /// surfacing. Unreadable files are skipped silently; a cancelled
    /// ask-each-time panel skips that file silently.
    @MainActor
    private func handleDroppedTorrents(_ urls: [URL]) async {
        for url in urls {
            guard let data = try? Data(contentsOf: url) else { continue }
            guard let savePath = await guiSaveFolder() else { continue }
            do {
                _ = try await viewModel.add(torrentData: data, savePath: savePath)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    /// Whether a dropped URL is a `.torrent` file. The 3e trap:
    /// `UTType(filenameExtension:)` returns an OPTIONAL — rather than
    /// resolve it (and own its nil path), compare the plain file extension:
    /// total, deterministic, never a crash. Non-`.torrent` drops
    /// (including directories and non-file payloads) are ignored silently.
    private func isTorrentFile(_ url: URL) -> Bool {
        url.pathExtension.caseInsensitiveCompare("torrent") == .orderedSame
    }

    /// Magnet add through the GUI rule (piece 5c): the sheet confirms the
    /// link; the save folder then comes from `guiSaveFolder` — under
    /// ask-each-time the chooser presents before the add. The
    /// AE/scripting magnet path never comes through here (resolution 3).
    private func addMagnetGUI(_ link: String) {
        Task { @MainActor in
            guard let savePath = await guiSaveFolder() else { return }
            perform { try await viewModel.addMagnet(link: link, savePath: savePath) }
        }
    }

    /// "Add Torrent File…" (decision 3): NSOpenPanel restricted to
    /// `.torrent`, multiple selection allowed, defaulting to the Downloads
    /// folder. Each chosen file's contents go to `add(torrentData:savePath:)`
    /// — the save folder comes from the GUI add rule (`guiSaveFolder`,
    /// piece 5c: ask-each-time presents the folder chooser first).
    private func addTorrentFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if let downloads = AppEnvironment.resolveDownloadsDirectory() {
            panel.directoryURL = downloads
        }
        // UTType(filenameExtension:) returns an OPTIONAL — if it cannot be
        // resolved, fall back to no type filter rather than crash
        // (executor-risk note).
        if let torrentType = UTType(filenameExtension: "torrent") {
            panel.allowedContentTypes = [torrentType]
        }
        panel.begin { response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor in
                for url in urls {
                    guard let data = try? Data(contentsOf: url) else { continue }
                    // GUI add rule (piece 5c): ask-each-time presents the
                    // folder chooser; cancelling skips this file silently.
                    guard let savePath = await guiSaveFolder() else { continue }
                    do {
                        _ = try await viewModel.add(torrentData: data, savePath: savePath)
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
            }
        }
    }
}

// MARK: - Column header

/// The sticky column header (column-headers requirement): Name | Status |
/// Progress, with the SAME column metrics as `TorrentRowView`'s main line
/// (`TorrentListColumns` — one source of truth, so the labels cannot drift
/// from the columns they name). Caption-sized secondary text: it reads as
/// chrome, not content. Rendered as the first element of the explicit
/// header band above the List (see `TorrentListView.body`'s composition
/// comment for why the band is a VStack, not a safe-area inset).
///
/// The header shows ONLY the three requirement columns — the speeds and
/// peer/seed counts live in each row's caption line (see `TorrentRowView`),
/// deliberately not extra columns (width rationale: `TorrentListColumns`).
private struct TorrentListHeaderView: View {
    var body: some View {
        HStack(spacing: TorrentListColumns.spacing) {
            // Name: the flexible column — matches the row's flexible name
            // frame exactly (maxWidth .infinity, leading).
            Text("Name")
                .frame(maxWidth: .infinity, alignment: .leading)
            // Status: fixed width, leading — matches the row's status cell.
            Text("Status")
                .frame(
                    width: TorrentListColumns.statusWidth,
                    alignment: .leading)
            // Progress: fixed width (bar + % text) — matches the row's
            // progress cell.
            Text("Progress")
                .frame(
                    width: TorrentListColumns.progressColumnWidth,
                    alignment: .leading)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.vertical, 6)
        .padding(.horizontal, TorrentListColumns.contentHorizontalPadding)
    }
}

// MARK: - Row

/// One list row (column-headers requirement): the main line carries the
/// three named columns — the torrent's display NAME, a STATUS text cell,
/// and the progress BAR (piece 5c's requirement) with its progress TEXT
/// readout beside it (the verified 3c `progressText` formatter is NOT
/// discarded — the bar is the requirement, the number is the readout).
///
/// A secondary CAPTION line under the main line carries the speeds and
/// peer/seed counts ("↓ 1.5 KB/s  ↑ 340.0 KB/s  Peers 12 (3 seeds)") —
/// the requirement's "also" data, kept out of the three named columns so
/// they stay exactly as asked and the row stays readable at the 480 pt
/// window minWidth (see `TorrentListColumns`' width rationale). All
/// readouts go through the pure `RowPresentation` formatters — the view
/// holds no formatting logic of its own.
struct TorrentRowView: View {
    let row: TorrentRow

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Main line: the three requirement columns, widths shared with
            // the header (`TorrentListColumns`).
            HStack(spacing: TorrentListColumns.spacing) {
                Text(row.displayName)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(row.statusText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(
                        width: TorrentListColumns.statusWidth,
                        alignment: .leading)
                    .foregroundStyle(.secondary)
                HStack(spacing: TorrentListColumns.progressInnerSpacing) {
                    // `TorrentRow.progress` is the engine's 0.0...1.0
                    // fraction — exactly ProgressView(value:)'s domain
                    // (total defaults to 1.0).
                    ProgressView(value: row.progress)
                        .frame(width: TorrentListColumns.progressBarWidth)
                    Text(row.progressText)
                        .monospacedDigit()
                        .frame(
                            width: TorrentListColumns.progressTextWidth,
                            alignment: .trailing)
                }
                .frame(
                    width: TorrentListColumns.progressColumnWidth,
                    alignment: .leading)
            }
            // Caption line: speeds + peer/seed counts (the requirement's
            // "also see" data). Monospaced digits keep the rate columns
            // from jittering as values change on the 1 s refresh.
            HStack(spacing: TorrentListColumns.captionSpacing) {
                Text(row.downSpeedText)
                Text(row.upSpeedText)
                Text(row.peerSeedText)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
        }
    }
}

// MARK: - Magnet sheet

/// Throwaway-simple magnet-link entry sheet (decision 3): one text field,
/// Add/Cancel. Step 5 owns the polish.
struct MagnetLinkSheet: View {
    /// Called with the trimmed link when the user confirms a non-empty
    /// entry. The caller dispatches the view-model call.
    let onAdd: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var link = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Magnet Link")
                .font(.headline)
            TextField("magnet:?xt=urn:btih:…", text: $link)
                .textFieldStyle(.roundedBorder)
                .frame(width: 420)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add") {
                    let trimmed = link.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    dismiss()
                    onAdd(trimmed)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(link.trimmingCharacters(
                    in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding()
    }
}