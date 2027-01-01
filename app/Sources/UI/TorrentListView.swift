// LittleTorrent — app layer: SwiftUI views.
//
// Views are THIN over the view model: no logic beyond binding and display.
// All behavior (add/remove/start/stop semantics, refresh, event wake-ups)
// lives in the view model. No bridge type is named here — the engine is
// consumed strictly as `any TorrentEngine` via AppEnvironment.
//
// Rows show the torrent NAME, a progress BAR and its progress TEXT beside
// it; a sticky Name | Status | Progress header sits above the list (Status
// and Progress widths are user-resizable and shared with the rows through
// ONE `TorrentColumnWidths` value); a per-row caption line carries the
// speeds and peer/seed counts (formatters: RowPresentation). The List
// iterates the view model's derived `visibleRows` (`rows` stays raw
// add-order for the AE surface); toolbar controls bind through the view
// model's setters, and dropped `.torrent` files route through the same GUI
// add rule as the toolbar menu.
//
// Chrome around the list: the "Blank Canvas" fix — a `ContentUnavailableView`
// OVERLAY on the List when nothing is visible (library empty vs filters
// matching nothing — `EmptyListState`, LibraryTotals.swift); status PILLS
// (pure `StatusPill` mapping; the nil-state row keeps the em-dash text);
// the status-bar FOOTER (`TorrentStatusFooter`) fed from
// `viewModel.globalTotals` (the GLOBAL seam: rows, never visibleRows).
// The app accent (`.tint`) is applied at the main scene's content
// (LittleTorrentApp.swift / Theme.swift).

import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - GUI entry

/// GUI entry point: a THIN observer of the process-wide app session
/// (`AppSessionHolder.shared`). The bootstrap lives in the holder, NOT in
/// this view: `@State` is window-scoped, so keeping the view model here
/// would lose it (and re-bootstrap a fresh, blank session) whenever the
/// main window was closed and reopened from the dock. Closing the window
/// tears down only the view — downloads continue; re-opening re-observes
/// the same state because bootstrap is idempotent.
///
/// While bootstrapping a plain text placeholder is shown — deliberately
/// plain text (the progress bars are per-row download indicators, not a
/// startup one). A bootstrap failure is shown as text, never a crash.
struct TorrentListContainerView: View {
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
        .task { await AppSessionHolder.shared.startBootstrapIfNeeded() }
    }
}

// MARK: - Column layout

/// The column metrics shared EXACTLY by `TorrentListHeaderView` and
/// `TorrentRowView`, so the sticky header's labels line up with the row
/// columns below it.
///
/// The Status and Progress widths are NOT literals here — they are
/// user-resizable state owned by `TorrentColumnWidths`, threaded from ONE
/// @State in `TorrentListView` into both the header and every row, so
/// header-over-column alignment is off the same value the resize writes.
/// What REMAINS here is layout chrome that is not column state: the HStack
/// spacing (forwarded from `TorrentColumnWidths.columnSpacing` so the
/// clamps' arithmetic and the real HStack can never disagree), the
/// horizontal padding, and the caption spacing.
///
/// Width rationale (window minWidth is 480): Name is flexible and
/// truncating (floored at `TorrentColumnWidths.nameMinimumWidth`); Status
/// defaults to 120 pt (fits "Downloading" + pill in full; the long labels
/// "Fetching metadata"/"Checking resume data" truncate at default and
/// resizing is what they're FOR); Progress defaults to 144 pt (80 pt bar
/// + 4 pt spacing + 60 pt monospaced % text — fits "100.0%" without
/// wrapping, and `.lineLimit(1)` makes a wrap impossible at any legal
/// width). Speeds and peer/seed counts live in a caption line inside each
/// row rather than extra columns — additional fixed columns would squeeze
/// the name toward nothing at the minimum width.
///
/// `contentHorizontalPadding` is applied BOTH to the header band and the
/// rows (via `listRowInsets`), so the header labels sit over their columns
/// by construction rather than depending on platform-default row insets.
private enum TorrentListColumns {
    /// The VALUE lives in `TorrentColumnWidths.columnSpacing`; this
    /// forwards so header, rows, and clamps all read ONE constant.
    static var spacing: CGFloat { TorrentColumnWidths.columnSpacing }
    /// Shared by the header band (pads itself) and the rows (via
    /// `listRowInsets`) — ONE value keeps the labels over their columns.
    static let contentHorizontalPadding: CGFloat = 12
    static let captionSpacing: CGFloat = 12
}

// MARK: - Torrent list

/// The torrent list: rows over the view model's derived `visibleRows`
/// (`rows` itself stays raw add-order for the AE `list`/`count` surface),
/// a sticky column header, toolbar filter/sort controls, a "+" add menu,
/// Properties, `.torrent` drag-and-drop, and a per-row context menu.
///
/// Multi-selection: the List carries the view model's `selection`
/// binding. Context-menu actions are SELECTION-AWARE in the standard Mac
/// way (`targetRows(for:)`): invoked on a row in the selection, they apply
/// to the whole selection (visible rows only); on an unselected row, to
/// that row alone. Enablement is any-target: available when at least one
/// target supports it (bulk actions never fail on rows that do not need
/// them — start-on-active and stop-on-stopped are idempotent; filtering
/// targets per row would make the menu's meaning depend on invisible
/// state).
struct TorrentListView: View {
    @ObservedObject var viewModel: TorrentListViewModel

    /// ONE @State both the header and every row read, so the header
    /// labels cannot drift from the columns they name. Seeded from the
    /// persisted preferences at init, written by the header's dividers
    /// through the pure clamps, and persisted on drag-end via
    /// `commitColumnWidths()`.
    @State private var columnWidths: TorrentColumnWidths

    @State private var showsMagnetSheet = false
    @State private var showsRemoveConfirmation = false
    /// The CONFIRMED removal re-reads these ids against the view model's
    /// LIVE rows before partitioning (see `confirmRemoval`), so a row that
    /// completed or vanished while the dialog was open is never deleted
    /// from a stale snapshot.
    @State private var pendingRemoval: [TorrentRow] = []
    /// SEEDED from `RemoveSelection.defaultDeleteFiles` every time the
    /// sheet opens — never a sticky user preference.
    @State private var pendingRemovalDeleteFiles = false
    @State private var actionError: String?
    /// The target torrent is set on the holder FIRST (see
    /// `openProperties(for:)`).
    @Environment(\.openWindow) private var openWindow

    init(viewModel: TorrentListViewModel) {
        self.viewModel = viewModel
        // `shared` is only nil if the daemon rejected the suite name,
        // effectively unreachable — the fallback is the plain defaults.
        _columnWidths = State(
            initialValue: PreferencesHolder.shared?.store.load().columnWidths
                ?? TorrentColumnWidths())
    }

    var body: some View {
        // Explicit VStack ABOVE the List — NOT `.safeAreaInset(edge: .top)`:
        // the safe-area-inset composition misplaced the header on some
        // macOS builds (header text rendered across a full-width hairline
        // at the list/toolbar boundary, and the band crowded the toolbar).
        // The same explicit stacking runs at the BOTTOM: a Divider +
        // `TorrentStatusFooter` below the List. The footer reads
        // `viewModel.globalTotals` — the GLOBAL seam (rows, never
        // visibleRows).
        VStack(spacing: 0) {
            TorrentListHeaderView(
                widths: $columnWidths,
                onCommit: commitColumnWidths)
            Divider()
            torrentList
            Divider()
            TorrentStatusFooter(totals: viewModel.globalTotals)
        }
        .sheet(isPresented: $showsMagnetSheet) {
            MagnetLinkSheet { link in
                addMagnetGUI(link)
            }
        }
        // The remove-confirmation sheet — the shared entry point's dialog
        // (the toolbar Remove button AND backspace/delete both open it;
        // see `beginRemoval`).
        .sheet(isPresented: $showsRemoveConfirmation) {
            RemoveConfirmationSheet(
                targets: pendingRemoval,
                deleteFiles: $pendingRemovalDeleteFiles) {
                confirmRemoval()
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

    private var torrentList: some View {
        List(viewModel.visibleRows, selection: selectionBinding) { row in
            TorrentRowView(
                row: row,
                columnWidths: columnWidths,
                isSelected: viewModel.selection.contains(row.id))
                .contextMenu {
                    let targets = targetRows(for: row)
                    let propertiesTarget = PropertiesEnablement.targetID(targets)
                    Button("Start") {
                        perform { try await viewModel.start(ids: targets.map(\.id)) }
                    }
                    .disabled(!targets.contains { $0.startEnabled })
                    // Force Start: the queue-limit escape hatch — runs a
                    // QUEUED torrent now even at/over the limit (derivation:
                    // RowPresentation.forceStartEnabled).
                    Button("Force Start") {
                        perform {
                            try await viewModel.forceStart(
                                ids: targets.map(\.id))
                        }
                    }
                    .disabled(!targets.contains { $0.forceStartEnabled })
                    // Move to Top: the queue-REORDERING sibling of Force
                    // Start — it does not escape the limit, it just
                    // guarantees the NEXT free slot goes to it (derivation:
                    // RowPresentation.moveToTopEnabled — queued only; the
                    // reorder would be inert on anything else).
                    Button("Move to Top") {
                        perform {
                            try await viewModel.moveToTop(
                                ids: targets.map(\.id))
                        }
                    }
                    .disabled(!targets.contains { $0.moveToTopEnabled })
                    Button("Pause") {
                        perform { try await viewModel.pause(ids: targets.map(\.id)) }
                    }
                    .disabled(!targets.contains { $0.pauseEnabled })
                    Button("Stop") {
                        perform { try await viewModel.stop(ids: targets.map(\.id)) }
                    }
                    .disabled(!targets.contains { $0.stopEnabled })
                    // No ellipsis — it shows a window, it does not ask for
                    // input.
                    Button("Properties") {
                        if let propertiesTarget {
                            openProperties(for: propertiesTarget)
                        }
                    }
                    .disabled(propertiesTarget == nil)
                    // Reveal in Finder: ANY-revealable enablement
                    // (`RevealInFinder.isEnabled`), NOT Properties'
                    // exactly-one — Finder selects many items in ONE
                    // window. The rows actually addressed are the
                    // revealable subset (a save-path-less row cannot be
                    // addressed). No ellipsis: it acts immediately.
                    Button(RevealInFinder.actionTitle) {
                        revealInFinder(
                            RevealInFinder.revealable(targets))
                    }
                    .disabled(!RevealInFinder.isEnabled(targets))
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
        // Non-`.torrent` drops are ignored silently — never a crash.
        // Handled files route through the PASSIVE shared rule
        // (handleDroppedTorrents → guiSaveFolder) — NOT the toolbar
        // menu's always-asks rule.
        .dropDestination(for: URL.self) { droppedURLs, _ in
            let torrentURLs = droppedURLs.filter { isTorrentFile($0) }
            guard !torrentURLs.isEmpty else { return false }
            // The action closure is nonisolated; view-model work hops
            // back to the main actor.
            Task { @MainActor in
                await handleDroppedTorrents(torrentURLs)
            }
            return true
        }
        // The backspace/delete key routes to the SAME `beginRemoval` the
        // toolbar button calls (see `handleDeleteKey`).
        // `.onDeleteCommand` is the sanctioned macOS surface for the
        // delete key; a `.keyboardShortcut` on the button cannot carry a
        // modifier-less key reliably, and a menu command would ignore the
        // list's selection context.
        .onDeleteCommand {
            handleDeleteKey()
        }
        .toolbar {
            // A toolbar TextField rather than `.searchable`: the window has
            // no navigation container, so `.searchable` would not render.
            // No explicit placement — declared first, it renders before
            // the status combo in the automatic trailing block.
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
                    Text("Stopped").tag(TorrentStatusFilter.stopped)
                    Text("Checking").tag(TorrentStatusFilter.checking)
                    Text("Fetching metadata").tag(TorrentStatusFilter.fetchingMetadata)
                }
            }
            ToolbarItem {
                Picker("Sort", selection: rowSortBinding) {
                    Text(RowSort.none.menuLabel).tag(RowSort.none)
                    Text(RowSort.name.menuLabel).tag(RowSort.name)
                    Text(RowSort.progress.menuLabel).tag(RowSort.progress)
                    Text(RowSort.state.menuLabel).tag(RowSort.state)
                }
            }
            // The "+" menu. Wrapped in a ToolbarItem: a bare Menu is not
            // ToolbarContent, which the multi-item builder's TupleContent
            // requires.
            ToolbarItem {
                Menu {
                    Button("Add Torrent File…") { addTorrentFiles() }
                    Button("Add Magnet Link…") { showsMagnetSheet = true }
                } label: {
                    Image(systemName: "plus")
                }
            }
            // Start/Stop toggle: ONE button whose icon and action flip
            // with the VISIBLE selection (`StartStopToggle` — see its
            // header for why a paused selection reads play). ICON-ONLY by
            // design. A nil action renders the disabled "Start"
            // affordance.
            ToolbarItem {
                let action = StartStopToggle.action(for: toolbarVisibleSelection)
                Button {
                    guard let action else { return }
                    performStartStop(action, targets: toolbarVisibleSelection)
                } label: {
                    Image(systemName: StartStopToggle.symbolName(for: action))
                }
                .help(StartStopToggle.title(for: action))
                .accessibilityLabel(StartStopToggle.title(for: action))
                .disabled(action == nil)
            }
            // Remove: the SHARED remove entry point (`beginRemoval`, the
            // same function the backspace/delete key invokes). ICON-ONLY
            // by design. Enablement is `RemoveSelection.isEnabled`
            // (non-empty selection) applied to the VISIBLE selection.
            ToolbarItem {
                Button {
                    beginRemoval(targets: toolbarVisibleSelection)
                } label: {
                    Image(systemName: RemoveSelection.toolbarSymbolName)
                }
                .help(RemoveSelection.helpDetail)
                .accessibilityLabel(RemoveSelection.actionTitle)
                .disabled(!RemoveSelection.isEnabled(
                    toolbarVisibleSelection))
            }
            // Reveal in Finder: ICON-ONLY by design — it sits beside
            // Properties, and icon-only keeps the pair from doubling the
            // block's width at the 480 pt minWidth. The symbol is
            // `RevealInFinder.toolbarSymbolName` (ONE constant, so the
            // view and the runtime probe cannot drift).
            ToolbarItem {
                Button {
                    revealInFinder(toolbarRevealTargets)
                } label: {
                    Image(systemName: RevealInFinder.toolbarSymbolName)
                }
                .help(RevealInFinder.actionTitle)
                .accessibilityLabel(RevealInFinder.actionTitle)
                .disabled(!RevealInFinder.isEnabled(
                    toolbarVisibleSelection))
            }
            // Properties: declared LAST (declaration order = visual
            // order in the automatic trailing block). CROWDING NOTE: the
            // block packs 8 items against the 480 pt minWidth — at the
            // minimum width macOS may collapse items into its own ⋯
            // overflow. Enabled only when exactly ONE torrent is
            // selected (PropertiesEnablement), applied to the VISIBLE
            // selection.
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
        // Rows carry the SAME horizontal padding as the header band, so
        // the header labels sit exactly over their columns.
        .listRowInsets(EdgeInsets(
            top: 2,
            leading: TorrentListColumns.contentHorizontalPadding,
            bottom: 2,
            trailing: TorrentListColumns.contentHorizontalPadding))
        // The "Blank Canvas" fix: an OVERLAY — not a replacement of the
        // List — because toolbar content is collected from the view
        // HIERARCHY, so replacing the List would drop the toolbar items,
        // the `.dropDestination`, and the selection wiring.
        .overlay {
            if let emptyState = viewModel.emptyListState {
                emptyStateView(emptyState)
            }
        }
    }

    /// The "Blank Canvas" fix's two honest cases, classified by the view
    /// model's `emptyListState` seam:
    ///  - `.libraryEmpty` — nothing added yet, with the add action;
    ///  - `.noFilterMatch` — filters hide everything (the standard macOS
    ///    pattern — Mail/Finder distinguish "no items" from "no
    ///    matches"), with the clear-filters action.
    @ViewBuilder
    private func emptyStateView(_ state: EmptyListState) -> some View {
        switch state {
        case .libraryEmpty:
            ContentUnavailableView {
                Label("Nothing Downloaded Yet", systemImage: "tray")
            } description: {
                Text("Add a torrent file or magnet link to start "
                   + "downloading — or drop a .torrent file here.")
            } actions: {
                Button("Add Torrent File…") { addTorrentFiles() }
            }
        case .noFilterMatch:
            ContentUnavailableView {
                Label("No Matching Torrents",
                      systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text("No torrents match the current name or status filter.")
            } actions: {
                Button("Clear Filters") {
                    viewModel.setNameFilter("")
                    viewModel.setStatusFilter(.all)
                }
            }
        }
    }

    /// Persists the column widths at drag-end: MERGE-ON-WRITE against the
    /// process-wide store — load the current state, apply ONLY the two
    /// width fields, save. A filter/sort or save-location changed
    /// elsewhere in the meantime is NEVER clobbered.
    private func commitColumnWidths() {
        guard let store = PreferencesHolder.shared?.store else { return }
        var merged = store.load()
        merged.columnWidths = columnWidths
        store.save(merged)
    }

    /// Runs a view-model operation and surfaces a failure as the alert.
    private func perform(_ operation: @escaping () async throws -> Void) {
        Task {
            do {
                try await operation()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    // MARK: Selection

    /// Routes platform selection changes through `setSelection(_:)` —
    /// never direct property assignment.
    private var selectionBinding: Binding<Set<TorrentRow.ID>> {
        Binding(get: { viewModel.selection },
                set: { viewModel.setSelection($0) })
    }

    /// The rows a context-menu action on `row` applies to: the WHOLE
    /// selection, in visible order, when `row` is part of it — else just
    /// `row` (the standard Mac context-menu contract — Finder, Mail).
    /// Ordered by `visibleRows` (not Set iteration order) so bulk actions
    /// are deterministic. Selected rows HIDDEN by the filter are excluded
    /// — an action never addresses torrents the user cannot see.
    private func targetRows(for row: TorrentRow) -> [TorrentRow] {
        guard viewModel.selection.contains(row.id) else { return [row] }
        return viewModel.visibleRows.filter { viewModel.selection.contains($0.id) }
    }

    // MARK: Properties invocation

    /// The EXACTLY-ONE rule (PropertiesEnablement) applied to the VISIBLE
    /// selection. nil (button disabled) for 0 or 2+ selected torrents.
    private var toolbarPropertiesTarget: TorrentID? {
        PropertiesEnablement.targetID(toolbarVisibleSelection)
    }

    /// The rows of the VISIBLE selection — the enablement derivations and
    /// the addressed rows are this property's inputs, the single
    /// derivation the context menu shares.
    private var toolbarVisibleSelection: [TorrentRow] {
        viewModel.visibleRows.filter { viewModel.selection.contains($0.id) }
    }

    /// Opens (or re-fronts) the Properties sub-window for `id`: the
    /// process-wide target is set FIRST — the window's content follows it,
    /// and re-invoking for the same torrent re-fronts the open window
    /// instead of duplicating it.
    private func openProperties(for id: TorrentID) {
        AppSessionHolder.shared.setPropertiesTarget(id)
        openWindow(id: TorrentPropertiesScene.id)
    }

    // MARK: Start/Stop toggle invocation

    /// Dispatches the toggle's action through the view model's BULK
    /// start/stop — the whole visible selection, one call each.
    private func performStartStop(
        _ action: StartStopToggle.Action, targets: [TorrentRow]
    ) {
        switch action {
        case .start:
            perform { try await viewModel.start(ids: targets.map(\.id)) }
        case .stop:
            perform { try await viewModel.stop(ids: targets.map(\.id)) }
        }
    }

    // MARK: Remove invocation

    /// The SHARED remove entry point — the ONE function the toolbar Remove
    /// button AND the backspace/delete key both invoke: opens the
    /// confirmation sheet, seeding its checkbox from
    /// `RemoveSelection.defaultDeleteFiles` (ON exactly when some selected
    /// row is proven incomplete). An empty target list opens nothing.
    private func beginRemoval(targets: [TorrentRow]) {
        guard !targets.isEmpty else { return }
        pendingRemoval = targets
        pendingRemovalDeleteFiles = RemoveSelection.defaultDeleteFiles(
            targets)
        showsRemoveConfirmation = true
    }

    /// The backspace/delete key's handler — the keyboard half of the
    /// shared entry point: routes to the SAME `beginRemoval` the toolbar
    /// button calls.
    ///
    /// THE TEXT-FIELD HAZARD (a real data-loss risk): a backspace typed
    /// into a text control belongs to THAT control, never to the list.
    /// The guard reads the key window's first responder: while a
    /// text-editing control owns it, this handler declines.
    private func handleDeleteKey() {
        guard RemoveSelection.isEnabled(toolbarVisibleSelection) else {
            return
        }
        guard TorrentListView.isDeleteKeySafe(
            responder: NSApp.keyWindow?.firstResponder) else { return }
        // No sheet in flight: the delete key must not stack a second
        // modal.
        guard !showsMagnetSheet && !showsRemoveConfirmation else { return }
        beginRemoval(targets: toolbarVisibleSelection)
    }

    /// FALSE while the key window's first responder is a text-editing
    /// control. TWO classes are needed because AppKit's text hierarchy
    /// does NOT funnel through one base: a field editor is an `NSTextView`
    /// (an `NSText` subclass), while `NSTextField` descends from
    /// `NSControl`, NOT `NSText` — both readings cover control and editor.
    /// Internal (not private) so the guard is unit-testable.
    static func isDeleteKeySafe(responder: Any?) -> Bool {
        guard let responder else { return true }
        return !(responder is NSText || responder is NSTextField)
    }

    /// Runs the CONFIRMED removal from the sheet's checkbox state:
    ///
    ///  - CHECKED: the per-row partition — TWO bulk calls in one perform,
    ///    KEEP-files ids FIRST, DELETE-files second. The order is
    ///    load-bearing under fail-fast: a failure in the keep pass aborts
    ///    before any file deletion is attempted.
    ///  - UNCHECKED: ONE bulk remove with deleteFiles: false.
    ///
    /// The partition is derived from the view model's LIVE rows, re-read
    /// at confirm time: the sheet holds a snapshot taken when it opened,
    /// and a torrent that COMPLETED (or vanished) while the dialog was
    /// open must never be deleted from the stale snapshot.
    private func confirmRemoval() {
        let ids = Set(pendingRemoval.map(\.id))
        let liveRows = viewModel.rows.filter { ids.contains($0.id) }
        showsRemoveConfirmation = false
        if pendingRemovalDeleteFiles {
            let plan = RemoveSelection.partition(liveRows)
            perform {
                try await viewModel.remove(
                    ids: plan.keepFiles, deleteFiles: false)
                try await viewModel.remove(
                    ids: plan.deleteFiles, deleteFiles: true)
            }
        } else {
            perform {
                try await viewModel.remove(
                    ids: liveRows.map(\.id), deleteFiles: false)
            }
        }
        pendingRemoval = []
    }

    // MARK: Reveal in Finder invocation

    /// The revealable subset of the visible selection (the same
    /// `RevealInFinder.revealable` the context menu applies — one rule,
    /// two entry points).
    private var toolbarRevealTargets: [TorrentRow] {
        RevealInFinder.revealable(toolbarVisibleSelection)
    }

    /// `activateFileViewerSelecting(_:)` — Finder's own Reveal semantics:
    /// ONE call with the full resolved array, so a multi-row selection
    /// yields ONE Finder window with every item SELECTED. Never
    /// `open(_:)`: that would launch a single-file torrent's own app
    /// instead of showing where it lives.
    ///
    /// The call returns VOID — no observable success signal — so the
    /// action reports only what it KNOWS: rows whose item is gone on disk
    /// are collected by `reveal` and reported in the existing action
    /// alert. The action never claims a success it cannot observe.
    private func revealInFinder(_ rows: [TorrentRow]) {
        let missing = RevealInFinder.reveal(rows) { urls in
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
        if !missing.isEmpty {
            actionError = RevealInFinder.missingItemsMessage(missing)
        }
    }

    // MARK: Filter/sort control bindings

    /// The setters publish AND write through to the injected
    /// PreferencesStore. NEVER assign the view model's properties
    /// directly.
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

    // MARK: GUI add rule — save location

    /// The save folder for a PASSIVE GUI add (`GuiSaveFolderRule.resolve`
    /// — the drop handler and the LaunchServices open path consume ONE
    /// rule). The toolbar "+" menu deliberately does NOT use this — it
    /// always asks (`toolbarAddSaveFolder` below).
    @MainActor
    private func guiSaveFolder() async -> URL? {
        await GuiSaveFolderRule.resolve()
    }

    /// The ALWAYS-ASKS rule for the toolbar "+" add paths
    /// (`GuiSaveFolderRule.resolveForToolbarAdd` — the chooser presents
    /// seeded with the fixed folder when configured). Cancelling returns
    /// nil and the caller skips the add.
    @MainActor
    private func toolbarAddSaveFolder() async -> URL? {
        await GuiSaveFolderRule.resolveForToolbarAdd()
    }

    /// Handles dropped URLs that passed the `.torrent` check: the shared
    /// add rule (`guiSaveFolder` — drops keep the passive behavior).
    /// Unreadable files are skipped silently.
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

    /// Whether a dropped URL is a `.torrent` file — a plain extension
    /// compare, total and deterministic.
    private func isTorrentFile(_ url: URL) -> Bool {
        url.pathExtension.caseInsensitiveCompare("torrent") == .orderedSame
    }

    /// Magnet add through the toolbar-add rule: cancelling the chooser
    /// adds nothing. The AE/scripting magnet path never comes through
    /// here.
    private func addMagnetGUI(_ link: String) {
        Task { @MainActor in
            guard let savePath = await toolbarAddSaveFolder() else { return }
            perform { try await viewModel.addMagnet(link: link, savePath: savePath) }
        }
    }

    /// "Add Torrent File…": NSOpenPanel restricted to `.torrent`,
    /// multiple selection allowed, defaulting to the Downloads folder;
    /// then ONE toolbar-add folder chooser for the whole batch —
    /// cancelling the chooser adds NOTHING.
    private func addTorrentFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if let downloads = AppEnvironment.resolveDownloadsDirectory() {
            panel.directoryURL = downloads
        }
        // UTType(filenameExtension:) returns an OPTIONAL — if it cannot
        // be resolved, fall back to no type filter rather than crash.
        if let torrentType = UTType(filenameExtension: "torrent") {
            panel.allowedContentTypes = [torrentType]
        }
        panel.begin { response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor in
                guard let savePath = await toolbarAddSaveFolder() else { return }
                for url in urls {
                    guard let data = try? Data(contentsOf: url) else { continue }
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

/// The sticky column header: Name | Status | Progress, with the SAME
/// column widths as `TorrentRowView`'s main line (one
/// `TorrentColumnWidths` value), so the labels cannot drift from the
/// columns they name.
///
/// RESIZABLE: each resizable column carries a `ColumnResizeDivider` at its
/// trailing boundary. The dividers are OVERLAYS on the column frames, not
/// HStack members: an HStack member would add spacing gaps the rows do not
/// have and misalign every column. Widths write through the pure clamps
/// and persist at drag-end via `TorrentListView.commitColumnWidths`.
private struct TorrentListHeaderView: View {
    @Binding var widths: TorrentColumnWidths
    let onCommit: () -> Void

    /// The clamp arithmetic's `availableContentWidth`. Sampled from a
    /// BACKGROUND GeometryReader — a foreground one would be greedy
    /// inside the VStack and squeeze the List. The initial value is the
    /// 480 pt minWidth's content width: a sane ceiling before the first
    /// layout pass lands.
    @State private var availableContentWidth: CGFloat = 480
        - 2 * TorrentListColumns.contentHorizontalPadding

    var body: some View {
        HStack(spacing: TorrentListColumns.spacing) {
            // Name: the flexible column. No divider — dragging
            // Status/Progress resizes it as the remainder.
            Text("Name")
                .frame(maxWidth: .infinity, alignment: .leading)
            Text("Status")
                .frame(
                    width: widths.statusWidth,
                    alignment: .leading)
                .overlay(alignment: .trailing) {
                    ColumnResizeDivider(
                        baseWidth: widths.statusWidth) { candidate in
                        widths.statusWidth = TorrentColumnWidths
                            .clampStatusWidth(
                                candidate,
                                alongside: widths.progressWidth,
                                availableContentWidth: availableContentWidth)
                    } onCommit: {
                        onCommit()
                    }
                    .offset(x: TorrentColumnWidths.columnSpacing / 2)
                }
            // Progress: its divider resizes the column total; the bar
            // inside stays fixed and the % text takes the remainder.
            Text("Progress")
                .frame(
                    width: widths.progressWidth,
                    alignment: .leading)
                .overlay(alignment: .trailing) {
                    ColumnResizeDivider(
                        baseWidth: widths.progressWidth) { candidate in
                        widths.progressWidth = TorrentColumnWidths
                            .clampProgressWidth(
                                candidate,
                                alongside: widths.statusWidth,
                                availableContentWidth: availableContentWidth)
                    } onCommit: {
                        onCommit()
                    }
                    .offset(x: TorrentColumnWidths.columnSpacing / 2)
                }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.vertical, 6)
        .padding(.horizontal, TorrentListColumns.contentHorizontalPadding)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear {
                        availableContentWidth =
                            geo.size.width
                            - 2 * TorrentListColumns.contentHorizontalPadding
                    }
                    .onChange(of: geo.size.width) { _, newWidth in
                        availableContentWidth =
                            newWidth
                            - 2 * TorrentListColumns.contentHorizontalPadding
                    }
            })
    }
}

// MARK: - Column resize divider

/// The drag handle at a resizable column's trailing boundary: a subtle
/// hairline in an 8 pt hit area, drag-to-resize with the platform's
/// resize cursor on hover.
///
/// Drag mechanics: translation is measured from the width at drag START
/// (`dragStartWidth`, captured on the first onChanged — a DragGesture has
/// no began callback), so the column tracks the cursor 1:1 no matter how
/// many clamp-adjusted intermediate values the binding wrote mid-drag.
/// `onResize` receives the RAW candidate width — clamping is the caller's
/// pure function, never here. `onCommit` fires once at drag-end: one
/// write per drag, not one per frame.
private struct ColumnResizeDivider: View {
    let baseWidth: CGFloat
    let onResize: (CGFloat) -> Void
    let onCommit: () -> Void

    /// @State (not a local) because the gesture's closures outlive a
    /// single body evaluation and the mid-drag re-renders must not reset
    /// it.
    @State private var dragStartWidth: CGFloat?

    var body: some View {
        Rectangle()
            .fill(Color.secondary.opacity(0.35))
            .frame(width: 1)
            .frame(width: 8, height: 16)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        if dragStartWidth == nil {
                            dragStartWidth = baseWidth
                        }
                        onResize((dragStartWidth ?? baseWidth)
                            + value.translation.width)
                    }
                    .onEnded { _ in
                        dragStartWidth = nil
                        onCommit()
                    }
            )
            // Cursor feedback: the platform's horizontal-resize cursor
            // while hovering (a hairline alone reads as decoration).
            .onHover { hovering in
                if hovering {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
    }
}

// MARK: - Row

/// One list row: the main line carries NAME, a STATUS pill (nil-state
/// rows keep the plain em-dash text), and the progress BAR with its
/// progress TEXT readout beside it. A secondary CAPTION line carries the
/// speeds and peer/seed counts — kept out of the three named columns so
/// the row stays readable at the 480 pt window minWidth. All readouts go
/// through the pure `RowPresentation` formatters.
///
/// RESIZABLE widths: the Status/Progress cells take their widths from the
/// SAME `TorrentColumnWidths` value the header renders — the row never
/// reads a width literal of its own.
///
/// `isSelected` switches the EXPLICIT colors (status pill tint, progress
/// bar tint) to their brighter selected-row variants: the selection
/// background stays dark blue in both appearances, where adaptive text
/// flips but explicit colors do not (Theme.swift).
struct TorrentRowView: View {
    let row: TorrentRow
    /// Required, not defaulted: a row that fell back to fresh defaults
    /// would silently disagree with the header the moment the user
    /// resized.
    let columnWidths: TorrentColumnWidths
    /// Whether the row is in the List's selection — the same set that
    /// drives the drawn selection background.
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: TorrentListColumns.spacing) {
                Text(row.displayName)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // The nil-state row keeps the plain em-dash text — an
                // unknown is not a guess. The pill fills the (resizable)
                // status column with tail truncation; resizing is the
                // escape for the long labels.
                if let pill = row.statusPill {
                    Label(row.statusText, systemImage: pill.systemImage)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(
                            width: columnWidths.statusWidth,
                            alignment: .leading)
                        .foregroundStyle(
                            isSelected ? pill.tint.selectedColor
                                       : pill.tint.color)
                } else {
                    Text(row.statusText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(
                            width: columnWidths.statusWidth,
                            alignment: .leading)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: TorrentColumnWidths.progressInnerSpacing) {
                    // The bar's width is FIXED: a resize gives the extra
                    // space to the % text.
                    // Tinted explicitly in BOTH states — the selected
                    // variant must not depend on scene-level inheritance.
                    ProgressView(value: row.progress)
                        .tint(isSelected ? Theme.selectedAccent
                                         : Theme.accent)
                        .frame(width: TorrentColumnWidths.progressBarWidth)
                    Text(row.progressText)
                        .monospacedDigit()
                        // lineLimit(1): the percent can TRUNCATE in a
                        // pathological font case, but never wrap.
                        .lineLimit(1)
                        .frame(
                            width: columnWidths.progressTextWidth,
                            alignment: .trailing)
                }
                .frame(
                    width: columnWidths.progressWidth,
                    alignment: .leading)
            }
            // Monospaced digits keep the rate columns from jittering on
            // the 1 s refresh.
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

// MARK: - Status footer

/// The status bar/footer at the bottom of the window: total
/// download/upload speed and the number of active torrents.
///
/// GLOBAL STATE — the footer always shows the global state, irrespective
/// of any filters. Values come from `viewModel.globalTotals` — the seam
/// that reads `rows` (the FULL library), NEVER `visibleRows`.
///
/// The speeds LEFT / active count RIGHT arrangement is the standard
/// torrent-client status bar (Transmission/qBittorrent). The footer shows
/// ALWAYS — an empty library reads the honest zeros.
private struct TorrentStatusFooter: View {
    let totals: LibraryTotals

    var body: some View {
        HStack(spacing: TorrentListColumns.captionSpacing) {
            Text(totals.downSpeedText)
            Text(totals.upSpeedText)
            // minLength keeps the pair from colliding at the 480 pt
            // minWidth.
            Spacer(minLength: TorrentListColumns.captionSpacing)
            Text(totals.activeText)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(1)
        .padding(.vertical, 6)
        .padding(.horizontal, TorrentListColumns.contentHorizontalPadding)
    }
}

// MARK: - Magnet sheet

/// The magnet-link entry sheet: one text field, Add/Cancel.
struct MagnetLinkSheet: View {
    /// Called with the trimmed link on confirm.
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

// MARK: - Remove confirmation sheet

/// The remove action's confirmation dialog, and the home of the ONE
/// checkbox that gates file deletion for the whole selection.
///
/// The checkbox SUBORDINATES to the per-row partition, never overrides
/// it — confirming with the box checked still partitions, so complete,
/// stopped, and unobserved rows keep their files. The message is
/// `RemoveSelection.helpDetail` reused VERBATIM (the dialog and the
/// tooltip cannot drift in what they promise). A selection containing
/// stopped rows shows `stoppedFilesNote` (the one deletion that can never
/// be performed). The sheet holds NO logic: confirm dismisses and calls
/// the owner's `confirmRemoval`.
struct RemoveConfirmationSheet: View {
    /// The owner re-reads these against live state at confirm time.
    let targets: [TorrentRow]
    /// A BINDING to the owner's seeded state — the sheet never
    /// re-derives it.
    @Binding var deleteFiles: Bool
    let onConfirm: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(targets.count == 1
                 ? "Remove 1 torrent?"
                 : "Remove \(targets.count) torrents?")
                .font(.headline)
            // Reused verbatim from the toolbar tooltip — one statement of
            // what Remove does to files, two surfaces.
            Text(RemoveSelection.helpDetail)
            Toggle(RemoveSelection.deleteFilesCheckboxLabel,
                   isOn: $deleteFiles)
            // Shown when the selection CONTAINS stopped rows — the dialog
            // says outright that their files cannot be deleted, instead
            // of letting the checkbox imply it.
            if targets.contains(where: { $0.state == .stopped }) {
                Text(RemoveSelection.stoppedFilesNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Remove") {
                    dismiss()
                    onConfirm()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
    }
}