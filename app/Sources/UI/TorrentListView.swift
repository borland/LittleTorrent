// LittleTorrent — app layer: SwiftUI views.
//
// Boundary discipline: this lives in app/Sources/UI/ and must
// never name a bridge type — only EngineLibtorrent/ touches the bridge. It
// names only the view model, the frozen Engine value types, and SwiftUI /
// AppKit platform APIs. The engine is consumed strictly as `any TorrentEngine`
// via AppEnvironment — no concrete engine type is named here.
//
// These views are THIN over the view model: no logic
// beyond binding and display. All behavior (add/remove/start/stop semantics,
// refresh, event wake-ups) lives in the view model and was proven headlessly
// through the LT_SELFTEST harness; this file only wires the UI to those
// methods.
//
// Rows show the torrent NAME (displayName, with the metadata fallback), a
// progress BAR (ProgressView) and the progress
// TEXT NUMBER (progressText) as the readout beside it (the bar is the
// at-a-glance readout, the number the precise one). A sticky Name | Status
// | Progress header sits above the list (the Status/Progress widths are
// user-resizable via the header's drag dividers and shared with the rows
// through ONE `TorrentColumnWidths` value — the
// layout chrome stays in `TorrentListColumns`) and a per-row caption line
// with the download/upload speeds and the connected peer/seed counts
// (formatters: RowPresentation).
// The List iterates the view model's derived `visibleRows`
// (the filter/sort pipeline — `rows` stays raw add-order for the AE
// surface); toolbar controls bind name/status/sort through
// the view model's setters, and dropped `.torrent` files route through the
// same GUI add rule as the toolbar menu.
//
// Three chrome pieces sit around that list, all thin over pure app-layer
// logic:
//  - the "Blank Canvas" fix — a `ContentUnavailableView` OVERLAY on the
//    List when nothing is visible, in the two honest cases (library empty
//    vs filters matching nothing — `EmptyListState`, LibraryTotals.swift);
//  - status PILLS — the Status column's text becomes a small colored
//    Label (SF Symbol + tint from the pure `StatusPill` mapping,
//    StatusPill.swift; the nil-state row keeps the em-dash text);
//  - the status-bar FOOTER below the List (`TorrentStatusFooter`) —
//    whole-library speed totals + active-torrent count, fed from
//    `viewModel.globalTotals` (the GLOBAL seam: rows, never visibleRows —
//    the footer shows the global state irrespective of any filters).
// The app accent (`.tint`) is applied at the main scene's content
// (LittleTorrentApp.swift / Theme.swift).

import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - GUI entry

/// GUI entry point: a THIN observer of the process-wide app session
/// (`AppSessionHolder.shared`). The composition root's
/// bootstrap lives in the holder, NOT in this view: `@State` is window-
/// scoped, so keeping the view model here would lose it (and re-bootstrap
/// a fresh, blank session) whenever the main window was closed and reopened
/// from the dock. The window only observes the holder's published state
/// and asks for bootstrap at most once (`startBootstrapIfNeeded`):
///
///  - Closing the main window tears down only the view — the holder retains
///    the view model and the running engine, so downloads continue.
///  - Re-opening the window (dock icon) re-observes the SAME state —
///    torrents, progress, filter/sort — because bootstrap is idempotent.
///
/// While bootstrapping a plain text placeholder is shown — it deliberately
/// stays plain text (the progress bars are per-row download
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

// MARK: - Column layout

/// The column metrics shared EXACTLY by `TorrentListHeaderView` and
/// `TorrentRowView`, so the sticky header's labels line up with the row
/// columns below it.
///
/// Width ownership:
/// the Status and Progress widths are NOT literals here — they are
/// user-resizable state owned by `TorrentColumnWidths` (its own file),
/// threaded from ONE @State in `TorrentListView` into BOTH the header (its
/// labels and drag dividers) and every row, so header-over-column alignment
/// is by construction off the same value the resize writes. What REMAINS
/// here is the layout CHROME that is not column state: the HStack spacing
/// (forwarded from `TorrentColumnWidths.columnSpacing` so the dynamic
/// clamps' Name-floor arithmetic and the real HStack can never disagree —
/// still ONE value), the horizontal padding, and the caption spacing.
///
/// Width rationale (window minWidth is 480): the three columns
/// are Name (flexible, truncating — absorbs the remainder, floored at
/// `TorrentColumnWidths.nameMinimumWidth`), Status (default 120 pt,
/// resizable ≥ 104 pt — the default fits "Downloading" + pill in full;
/// the measurement is recorded in TorrentColumnWidths.swift; the long
/// labels "Fetching metadata"/"Checking resume data" still truncate at
/// default and are what resizing is FOR) and
/// Progress (default 144 pt total = 80 pt bar + 4 pt spacing + 60 pt
/// monospaced % text, resizable ≥ 134 pt — the budget fits "100.0%"
/// without wrapping, and `.lineLimit(1)` makes a wrap impossible at any
/// legal width). The status PILLS share the same
/// column and truncation contract as the header label. The speeds and
/// peer/seed counts live in a SECOND caption line inside each row (see
/// `TorrentRowView`) rather than extra columns: there are
/// exactly three columns, and a caption line keeps the row readable at
/// 480 pt (defaults there total 120 + 144 + 2×8 spacing = 280 pt of the
/// 456 pt content width, leaving Name 176 pt — additional fixed columns
/// would squeeze the name toward nothing at the minimum width).
///
/// Horizontal breathing room is `contentHorizontalPadding`, applied BOTH to
/// the header band (directly) and to the rows (via `listRowInsets`), so the
/// header labels sit over their columns BY CONSTRUCTION — the alignment no
/// longer depends on an unmeasurable platform-default row inset.
private enum TorrentListColumns {
    /// HStack spacing between columns, shared by header and rows. The
    /// VALUE lives in `TorrentColumnWidths.columnSpacing` (the dynamic
    /// clamps need it for the Name-floor arithmetic); this forwards so
    /// header, rows, and clamps all read ONE constant.
    static var spacing: CGFloat { TorrentColumnWidths.columnSpacing }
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
/// text), a sticky COLUMN HEADER above the list (Name | Status | Progress —
/// `TorrentListHeaderView`, widths
/// shared with the rows via `TorrentListColumns`), toolbar filter/sort
/// controls bound through the view model's setters, a toolbar "+" add menu,
/// a toolbar/context-menu Properties invocation (exactly-one-selected rule,
/// `PropertiesEnablement`),
/// `.torrent` drag-and-drop, and a per-row context
/// menu.
/// The List iterates `viewModel.visibleRows` — the DERIVED, filtered and
/// sorted display list (`rows` itself stays raw add-order
/// for the AE `list`/`count` surface).
///
/// Multi-selection: the List carries the view model's
/// `selection` binding, so rows are selectable with the platform's standard
/// multi-select interactions (click, cmd-click, shift-click, cmd-A). The
/// context-menu actions are SELECTION-AWARE in the standard Mac way
/// (`targetRows(for:)`): invoked on a row that is part of the current
/// selection, they apply to the WHOLE selection (visible rows only —
/// filter-hidden selected torrents are excluded); invoked on an unselected
/// row, they apply to just that row. Enablement is any-target: the action
/// is available when at least one target row supports it (a bulk Start on a
/// mixed selection also touches the already-active rows — the engine's
/// resume is idempotent there, and the view model's stop-on-stopped is an
/// idempotent no-op, so bulk actions never fail on rows that do not need
/// them; filtering targets per row would make the menu's meaning depend on
/// invisible state).
struct TorrentListView: View {
    @ObservedObject var viewModel: TorrentListViewModel

    /// The resizable Status/Progress column widths: ONE @State — the single runtime source of truth BOTH
    /// the header (labels + drag dividers) and every row read, so the
    /// header labels cannot drift from the columns they name. Seeded from
    /// the persisted preferences at init (the house store pattern), written
    /// by the header's dividers through the pure clamps
    /// (`TorrentColumnWidths.clampStatusWidth`/`clampProgressWidth`), and
    /// persisted on drag-end via `commitColumnWidths()` (merge-on-write —
    /// the list view owns ONLY the two width fields; a filter or
    /// save-location change elsewhere is never clobbered, the same
    /// disjoint-holder discipline `writeThrough` documents in the view
    /// model).
    @State private var columnWidths: TorrentColumnWidths

    /// Drives the magnet-link sheet.
    @State private var showsMagnetSheet = false
    /// Drives the remove-confirmation sheet (the shared entry point's
    /// "are you sure" dialog).
    @State private var showsRemoveConfirmation = false
    /// The selection awaiting removal confirmation — the rows the sheet
    /// was opened with. The CONFIRMED removal re-reads these ids against
    /// the view model's LIVE rows before partitioning (see
    /// `confirmRemoval`), so a row that completed or vanished while the
    /// dialog was open is never deleted from a stale snapshot.
    @State private var pendingRemoval: [TorrentRow] = []
    /// The confirmation sheet's checkbox state — SEEDED from
    /// `RemoveSelection.defaultDeleteFiles` every time the sheet opens
    /// (never a sticky user preference: the default is derived from the
    /// selection's download state, per the requirement).
    @State private var pendingRemovalDeleteFiles = false
    /// Last action failure's message, shown in an alert; nil when there is
    /// nothing to show.
    @State private var actionError: String?
    /// Opens the Properties sub-window — the
    /// platform scene action; the target torrent is set on the holder FIRST
    /// (see `openProperties(for:)`).
    @Environment(\.openWindow) private var openWindow

    init(viewModel: TorrentListViewModel) {
        self.viewModel = viewModel
        // Seed the widths from the persisted preferences — the SAME
        // process-wide holder the toolbar/preferences window use (the test
        // path's guard makes the holder ephemeral there; `shared` is
        // only nil if the daemon rejected the suite name, effectively
        // unreachable — the fallback is the plain defaults).
        _columnWidths = State(
            initialValue: PreferencesHolder.shared?.store.load().columnWidths
                ?? TorrentColumnWidths())
    }

    var body: some View {
        // Column-header band: an explicit VStack ABOVE the List — NOT
        // `.safeAreaInset(edge: .top)`: the safe-area-inset composition
        // misplaced the header on some macOS builds — the header text
        // rendered across a full-width hairline at the top of the
        // list/toolbar boundary (the "line through the text") and the band
        // crowded the toolbar. Explicit stacking is deterministic: the
        // header + Divider lay out below the window toolbar, the List stays
        // the scrolling surface (its selection / context-menu / drop /
        // toolbar wiring untouched) and the header never scrolls away.
        //
        // The same explicit stacking runs at the BOTTOM: a Divider +
        // `TorrentStatusFooter` below the List —
        // the same deterministic-composition reasoning as the header band
        // applies (no safe-area inset on either end). The footer reads
        // `viewModel.globalTotals` — the GLOBAL seam (rows, never
        // visibleRows; the footer shows the global state irrespective of
        // any filters, documented at the seam in TorrentListViewModel.swift).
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
        // The remove-confirmation sheet — the shared entry point's "are
        // you sure" dialog (the toolbar Remove button AND the
        // backspace/delete key both open it; see `beginRemoval`).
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

    /// The torrent List itself: it iterates the view model's
    /// derived `visibleRows` (always fresh — the three @Published
    /// filter/sort properties drive re-renders). NEVER `rows` here: `rows`
    /// stays raw add-order so the AE surface is unaffected by the display
    /// filters.
    /// The selection binding makes rows selectable
    /// (multi-select included) and routes selection changes to the view
    /// model, which prunes the set to surviving rows itself.
    private var torrentList: some View {
        List(viewModel.visibleRows, selection: selectionBinding) { row in
            TorrentRowView(row: row, columnWidths: columnWidths)
                .contextMenu {
                    // The action targets: the whole selection when this row
                    // is part of it, else just this row (standard Mac
                    // context-menu semantics — see the type doc).
                    let targets = targetRows(for: row)
                    // The Properties target: the
                    // EXACTLY-ONE rule (PropertiesEnablement) over the same
                    // selection-aware targets — a bulk selection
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
                    // Force Start: the queue-limit escape hatch — runs a
                    // QUEUED torrent now even at/over the limit
                    // (setAutoManage(false)+resume; the derivation lives in
                    // RowPresentation.forceStartEnabled: queued only — a
                    // paused torrent is a user hold that Start resumes, an
                    // active torrent has nothing to force, a stopped
                    // torrent's Start is the re-add path, which restores
                    // the normal queue-managed state only when the record
                    // carries the forceStarted marker). Beside Start: it IS a start,
                    // the queue-defying one. Any-target enablement, same
                    // as its neighbours.
                    Button("Force Start") {
                        perform {
                            try await viewModel.forceStart(
                                ids: targets.map(\.id))
                        }
                    }
                    .disabled(!targets.contains { $0.forceStartEnabled })
                    // Move to Top: the queue-REORDERING sibling of Force
                    // Start — it does not escape the limit (the torrent
                    // still waits for a free slot), it just guarantees the
                    // NEXT free slot goes to it. Any-target enablement from
                    // the ONE derivation (RowPresentation.moveToTopEnabled:
                    // queued only — a hard-paused or force-started torrent
                    // is out of the queue manager's lists, so the reorder
                    // would be inert even though the torrent KEEPS a queue
                    // position; an active torrent holds a slot already, a
                    // stopped torrent has no engine membership). Beside
                    // Force Start: both are the queue-management pair; the
                    // action routes through the view model's bulk moveToTop
                    // over the selection-aware targets.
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
                    // Properties: grouped with the
                    // non-destructive actions, above the Divider that
                    // separates removal. No ellipsis — it shows a window, it
                    // does not ask for input.
                    Button("Properties") {
                        if let propertiesTarget {
                            openProperties(for: propertiesTarget)
                        }
                    }
                    .disabled(propertiesTarget == nil)
                    // Reveal in Finder:
                    // selection-aware like Start/Pause/Stop/Remove — the
                    // ANY-revealable rule (`RevealInFinder.isEnabled` over
                    // the same selection-aware targets), NOT Properties'
                    // exactly-one: Finder selects many items in ONE window,
                    // so a bulk selection is meaningful here. The rows
                    // actually addressed are the revealable subset (a
                    // save-path-less row cannot be addressed). No ellipsis:
                    // it acts immediately, it does not ask for input.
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
        // Drag-and-drop of `.torrent` files. Non-`.torrent` drops are
        // ignored silently — never a crash. Each handled file routes
        // through the PASSIVE shared rule (handleDroppedTorrents →
        // guiSaveFolder) — NOT the toolbar menu's always-asks rule.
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
        // The backspace/delete key — the KEYBOARD half of the shared
        // remove entry point: it routes to the SAME `beginRemoval` the
        // toolbar button calls (see `handleDeleteKey`), with the
        // text-field hazard guard and the toolbar button's own
        // enablement. `.onDeleteCommand` is the sanctioned macOS surface
        // for the delete key (the platform's own "delete the selected
        // item" command); a `.keyboardShortcut` on the button cannot
        // carry a modifier-less key reliably, and a menu command would
        // ignore the list's selection context.
        .onDeleteCommand {
            handleDeleteKey()
        }
        .toolbar {
            // Filter/sort controls — thin bindings through the view model's
            // setters (setNameFilter/setStatusFilter/setRowSort publish AND
            // write through; never property assignment). A toolbar TextField
            // rather than `.searchable`: the window has no navigation
            // container, so `.searchable` would not render. The textbox carries NO explicit
            // placement, so it joins the automatic (trailing) block of
            // controls — declared first here, it renders immediately BEFORE
            // the status combo.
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
                    // Labels come from RowSort.menuLabel (AppPreferences.swift):
                    // `.none` renders as "Added Order" (the mode keeps rows in
                    // add order; the label says what the order IS).
                    Text(RowSort.none.menuLabel).tag(RowSort.none)
                    Text(RowSort.name.menuLabel).tag(RowSort.name)
                    Text(RowSort.progress.menuLabel).tag(RowSort.progress)
                    Text(RowSort.state.menuLabel).tag(RowSort.state)
                }
            }
            // The "+" menu. Wrapped in a ToolbarItem: a bare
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
            // Start/Stop toggle: ONE button whose icon and action flip
            // with the VISIBLE selection (`StartStopToggle.action` — the
            // isActive-first rule: Start binds the context menu's SAME
            // `startEnabled` predicate; the stop icon binds
            // `TorrentState.isActive`, STRICTER than the menu's
            // `stopEnabled` by design — StartStopToggle.swift's header
            // records why a paused selection reads play). Declared
            // between the "+" menu and the Remove button,
            // so it renders fourth-from-right in the automatic trailing
            // block (declaration order = visual order — the rule the
            // Properties comment below records). ICON-ONLY by design (the
            // same reading as Reveal in Finder beside it). The symbol
            // and the title come from the derivation's TOTAL
            // functions — a nil action (nothing admitted: empty selection
            // or all states unobserved) renders the disabled "Start"
            // affordance. Enablement is exactly `action == nil`, applied
            // to the VISIBLE selection (the same
            // never-address-a-filter-hidden-torrent discipline as
            // `toolbarRevealTargets`).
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
            // Remove: the toolbar delete button — the SHARED remove entry
            // point (`beginRemoval`, the same function the backspace/delete
            // key invokes): it opens the confirmation sheet, whose
            // checkbox gates the per-torrent file handling decided by
            // `RemoveSelection.partition` — a row's files are deleted ONLY
            // when its data is proven incomplete (complete, Stopped, and
            // not-yet-observed rows keep theirs — see that file's header
            // for why completeness cannot be a state-equality test, and
            // its section 5 for how the checkbox composes with the
            // partition). Declared between Start/Stop and Reveal in
            // Finder, so it renders third-from-right in the automatic
            // trailing block (declaration order = visual order — the rule
            // the Properties comment below records). ICON-ONLY by design
            // (the same reading as its neighbours). The tooltip carries
            // the conditional file handling in full
            // (`RemoveSelection.helpDetail`); the accessibility label is
            // the action's name (`actionTitle`). Enablement is the
            // derivation's `isEnabled` (non-empty selection) applied to
            // the VISIBLE selection (the same
            // never-address-a-filter-hidden-torrent discipline as
            // `toolbarRevealTargets`).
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
            // Reveal in Finder: declared
            // between the "+" menu and Properties, so it renders second-
            // from-right in the automatic trailing block (declaration order
            // = visual order — the rule the Properties comment below
            // records). ICON-ONLY by design (unlike Properties, whose Label
            // keeps its title
            // — the two actions sit side by side and the icon-only reading
            // keeps the pair from doubling the block's width at the 480 pt
            // minWidth). The symbol is `RevealInFinder.toolbarSymbolName`
            // ("folder" — ONE constant, so the view and the runtime
            // probe cannot drift). Enablement binds the SAME pure
            // derivation as the context menu (`RevealInFinder.isEnabled`
            // — any-revealable, not exactly-one), applied to the VISIBLE
            // selection (the same never-address-a-filter-hidden-torrent
            // discipline as `toolbarPropertiesTarget`).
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
            // Properties: declared LAST, so it
            // renders at the rightmost end of the automatic trailing block
            // (declaration order = visual order — the same rule the filter
            // textbox's comment above records). CROWDING NOTE: the trailing
            // block packs 8 items against the 480 pt minWidth — at the
            // minimum width macOS may collapse items into its own ⋯
            // overflow (the platform's behavior; a known residual as the
            // block grows). Enabled only when exactly ONE
            // torrent is selected (PropertiesEnablement), applied to the
            // VISIBLE selection so the button never
            // addresses a filter-hidden torrent.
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
        // The "Blank Canvas" fix: an OVERLAY — not a replacement of the
        // List — so the
        // List keeps everything the empty state must not lose: the toolbar
        // items (filters, "+", Start/Stop, Remove, Reveal in Finder, Properties — toolbar
        // content is collected from the view HIERARCHY, so replacing the
        // List would drop them),
        // the `.dropDestination` (drag a .torrent onto the empty area and
        // it still adds), and the selection wiring. The overlay is passive
        // except for its own button; with zero visible rows there is
        // nothing behind it to intercept.
        .overlay {
            if let emptyState = viewModel.emptyListState {
                emptyStateView(emptyState)
            }
        }
    }

    /// The "Blank Canvas" fix's two honest cases, kept
    /// DISTINCT by `EmptyListState` (LibraryTotals.swift — the view model's
    /// `emptyListState` seam classifies; this view holds no logic):
    ///  - `.libraryEmpty` — nothing added yet: the onboarding case, with
    ///    the add action (the same GUI add rule as the toolbar "+").
    ///  - `.noFilterMatch` — the filters hide every torrent: the
    ///    search-misses case (the standard macOS pattern — Mail/Finder
    ///    distinguish "no items" from "no matches"), with the clear-
    ///    filters action through the view model's setters (never direct
    ///    assignment).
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

    /// Persists the column widths at drag-end:
    /// MERGE-ON-WRITE against the process-wide store — load the CURRENT
    /// state, apply ONLY the two width fields this view owns, save the
    /// merged result. A filter/sort changed via the toolbar or a
    /// save-location changed via the preferences window in the meantime is
    /// NEVER clobbered (the same disjoint-holder discipline
    /// `TorrentListViewModel.writeThrough` and
    /// `PreferencesModel.update(saveLocation:)` document). The @State was
    /// already clamped live during the drag; the persisted value is the
    /// same in-band value (PreferencesStore.load sanitizes on the read
    /// side too). Nil store (unreachable in production): the widths stay
    /// session-only.
    private func commitColumnWidths() {
        guard let store = PreferencesHolder.shared?.store else { return }
        var merged = store.load()
        merged.columnWidths = columnWidths
        store.save(merged)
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

    // MARK: Selection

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

    // MARK: Properties invocation

    /// The toolbar's Properties target: the EXACTLY-ONE rule
    /// (PropertiesEnablement) applied to the VISIBLE selection — the same
    /// "never address a filter-hidden torrent" discipline `targetRows(for:)`
    /// documents for the context menu. nil (button disabled) for 0 or 2+
    /// visible selected torrents.
    private var toolbarPropertiesTarget: TorrentID? {
        PropertiesEnablement.targetID(toolbarVisibleSelection)
    }

    /// The rows of the VISIBLE selection (the Reveal in Finder AND the
    /// Start/Stop toggle toolbar buttons): the same
    /// never-address-a-filter-hidden-torrent reading
    /// `toolbarPropertiesTarget` applies, as RAW rows — the enablement
    /// derivations (`RevealInFinder.isEnabled`, `StartStopToggle.action`)
    /// and the addressed rows (`RevealInFinder.revealable`) are that
    /// property's inputs, the single-derivation discipline the context
    /// menu shares.
    private var toolbarVisibleSelection: [TorrentRow] {
        viewModel.visibleRows.filter { viewModel.selection.contains($0.id) }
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

    // MARK: Start/Stop toggle invocation

    /// Dispatches the toggle's action through the view model's BULK
    /// start/stop — the whole visible selection, in one call each. The
    /// bulk contract absorbs rows that do not need the action
    /// (start-on-active resumes idempotently, stop-on-stopped is a
    /// no-op — TorrentListView's type doc), so the addressed set is
    /// never filtered per row.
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
    /// button AND the backspace/delete key both invoke (the requirement's
    /// "same function"): it opens the confirmation sheet for the given
    /// rows, seeding the sheet's checkbox from
    /// `RemoveSelection.defaultDeleteFiles` (the derivation's reading of
    /// the selection's download state — ON exactly when some selected row
    /// is proven incomplete, so the default and the deletion the checkbox
    /// gates can never disagree). An empty target list addresses nothing
    /// and opens nothing.
    private func beginRemoval(targets: [TorrentRow]) {
        guard !targets.isEmpty else { return }
        pendingRemoval = targets
        pendingRemovalDeleteFiles = RemoveSelection.defaultDeleteFiles(
            targets)
        showsRemoveConfirmation = true
    }

    /// The backspace/delete key's handler — the keyboard half of the
    /// shared entry point: it routes to the SAME `beginRemoval` the
    /// toolbar button calls, over the SAME visible selection, under the
    /// SAME enablement.
    ///
    /// THE TEXT-FIELD HAZARD (a real data-loss risk): a backspace typed
    /// into the filter textbox — or any other text control — belongs to
    /// THAT control, never to the list. The guard below reads the key
    /// window's first responder: while a text-editing control owns it
    /// (the control itself or its field editor — `isDeleteKeySafe` covers
    /// both AppKit text classes), the delete key is the control's own
    /// editing command and this handler declines. The check is a pure
    /// predicate over the responder (`isDeleteKeySafe`), unit-tested
    /// headlessly with real AppKit controls.
    private func handleDeleteKey() {
        // Enablement parity with the toolbar button: an empty visible
        // selection addresses nothing (the same `isEnabled` the button's
        // `.disabled` binds).
        guard RemoveSelection.isEnabled(toolbarVisibleSelection) else {
            return
        }
        // The text-field hazard guard (see the type doc above).
        guard TorrentListView.isDeleteKeySafe(
            responder: NSApp.keyWindow?.firstResponder) else { return }
        // No sheet in flight: the delete key must not stack a second
        // modal over the magnet sheet or an already-open confirmation.
        guard !showsMagnetSheet && !showsRemoveConfirmation else { return }
        beginRemoval(targets: toolbarVisibleSelection)
    }

    /// Whether the delete key may be read as "remove torrents" — FALSE
    /// while the key window's first responder is a text-editing control.
    /// TWO classes, because AppKit's text hierarchy does NOT funnel
    /// through one base: an editing `NSTextField`'s field editor is an
    /// `NSTextView` (an `NSText` subclass), while `NSTextField` itself
    /// descends from `NSControl`, NOT `NSText` (verified: `tf is NSText`
    /// is statically always false) — so BOTH readings are needed to
    /// cover the control and its editor. Internal (not private) so the
    /// hazard guard is unit-testable with real AppKit controls; nil (no
    /// key window / no responder) is SAFE — with no responder there is
    /// no text control to steal the key from.
    static func isDeleteKeySafe(responder: Any?) -> Bool {
        guard let responder else { return true }
        return !(responder is NSText || responder is NSTextField)
    }

    /// Runs the CONFIRMED removal from the sheet's checkbox state:
    ///
    ///  - CHECKED: the per-row partition — TWO bulk calls in one perform,
    ///    the KEEP-files ids FIRST, the DELETE-files ids second. The
    ///    order is load-bearing under the bulk contract's fail-fast: a
    ///    failure in the keep pass aborts before any file deletion is
    ///    attempted. Checking the box never widens the deletion beyond
    ///    the partition's delete side (complete, stopped, and unobserved
    ///    rows keep their files — RemoveSelection's file header section
    ///    5). Empty id lists are successful no-ops, so neither call needs
    ///    a guard.
    ///  - UNCHECKED: ONE bulk remove with deleteFiles: false — every
    ///    selected row leaves the app, no files are touched.
    ///
    /// The partition (and the unchecked path's id list) is derived from
    /// the view model's LIVE rows, re-read at confirm time: the sheet
    /// holds a snapshot taken when it opened, and a torrent that
    /// COMPLETED (or vanished) while the dialog was open must never be
    /// deleted from the stale snapshot — the conservative rule holds
    /// across the dialog's lifetime, not just at its opening.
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

    /// The toolbar button's addressed rows: the revealable subset of the
    /// visible selection (the same `RevealInFinder.revealable` the context
    /// menu applies to its selection-aware targets — one rule, two entry
    /// points).
    private var toolbarRevealTargets: [TorrentRow] {
        RevealInFinder.revealable(toolbarVisibleSelection)
    }

    /// Selects each target row's disk item in Finder (the platform call
    /// the pure `RevealInFinder.reveal` resolves and dedupes for).
    ///
    /// `activateFileViewerSelecting(_:)` — Finder's own Reveal semantics:
    /// ONE call with the full resolved array, so a multi-row selection
    /// yields ONE Finder window with every item SELECTED. Never
    /// `open(_:)`: that would launch a single-file torrent's own app
    /// (a movie's player) instead of showing where it lives.
    ///
    /// Honest behavior: the call returns VOID — no observable success
    /// signal — so the action reports only what it KNOWS: rows whose
    /// item is gone on disk (removed/moved since the download) are
    /// collected by `reveal` and reported in the existing action alert.
    /// The action never claims a success it cannot observe.
    private func revealInFinder(_ rows: [TorrentRow]) {
        let missing = RevealInFinder.reveal(rows) { urls in
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
        if !missing.isEmpty {
            actionError = RevealInFinder.missingItemsMessage(missing)
        }
    }

    // MARK: Filter/sort control bindings

    /// Bindings for the toolbar controls. The setters publish AND
    /// write through to the injected PreferencesStore. NEVER assign the
    /// view model's properties directly.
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

    /// The save folder for a PASSIVE GUI add — the SHARED rule
    /// (`GuiSaveFolderRule.resolve`, GuiSaveFolder.swift: the drop
    /// handler and the LaunchServices open path consume ONE rule, not two
    /// drifting copies). The toolbar "+" menu deliberately does NOT use
    /// this — it always asks (`toolbarAddSaveFolder` below). The rule and
    /// its provenance (including the AE path's deliberate exclusion) are
    /// documented in GuiSaveFolder.swift.
    @MainActor
    private func guiSaveFolder() async -> URL? {
        await GuiSaveFolderRule.resolve()
    }

    /// The save folder for the toolbar "+" add paths — the ALWAYS-ASKS
    /// rule (`GuiSaveFolderRule.resolveForToolbarAdd`, GuiSaveFolder.swift:
    /// the chooser presents seeded with the fixed folder when one is
    /// configured, so the user can pick a non-standard destination inside
    /// the add flow; Enter accepts the seed). Cancelling returns nil and
    /// the caller skips the add — nothing is added.
    @MainActor
    private func toolbarAddSaveFolder() async -> URL? {
        await GuiSaveFolderRule.resolveForToolbarAdd()
    }

    /// Handles dropped URLs that passed the `.torrent` check: the shared
    /// add rule (`guiSaveFolder` — NOT the toolbar's always-asks rule;
    /// drops keep the passive behavior), the same error surfacing.
    /// Unreadable files are skipped silently; a cancelled ask-each-time
    /// panel skips that file silently.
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

    /// Whether a dropped URL is a `.torrent` file.
    /// `UTType(filenameExtension:)` returns an OPTIONAL — rather than
    /// resolve it (and own its nil path), compare the plain file extension:
    /// total, deterministic, never a crash. Non-`.torrent` drops
    /// (including directories and non-file payloads) are ignored silently.
    private func isTorrentFile(_ url: URL) -> Bool {
        url.pathExtension.caseInsensitiveCompare("torrent") == .orderedSame
    }

    /// Magnet add through the toolbar-add rule: the sheet confirms the
    /// link, then the ALWAYS-ASKS folder chooser presents (seeded with
    /// the fixed folder when configured — the user can pick a
    /// non-standard destination inside this add flow); cancelling the
    /// chooser adds nothing. The AE/scripting magnet path never comes
    /// through here.
    private func addMagnetGUI(_ link: String) {
        Task { @MainActor in
            guard let savePath = await toolbarAddSaveFolder() else { return }
            perform { try await viewModel.addMagnet(link: link, savePath: savePath) }
        }
    }

    /// "Add Torrent File…": NSOpenPanel restricted to
    /// `.torrent`, multiple selection allowed, defaulting to the Downloads
    /// folder; then ONE toolbar-add folder chooser for the whole batch
    /// (the user can pick a non-standard destination inside this add
    /// flow; Enter accepts the seeded fixed folder). Each chosen file's
    /// contents go to `add(torrentData:savePath:)` with that folder.
    /// Cancelling the chooser adds NOTHING — no file is added, matching
    /// the requirement's cancel semantics.
    private func addTorrentFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if let downloads = AppEnvironment.resolveDownloadsDirectory() {
            panel.directoryURL = downloads
        }
        // UTType(filenameExtension:) returns an OPTIONAL — if it cannot be
        // resolved, fall back to no type filter rather than crash.
        if let torrentType = UTType(filenameExtension: "torrent") {
            panel.allowedContentTypes = [torrentType]
        }
        panel.begin { response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor in
                // Toolbar-add rule: one chooser for the whole batch — a
                // cancel skips every file (nothing is added).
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

/// The sticky column header: Name | Status |
/// Progress, with the SAME column widths as `TorrentRowView`'s main line —
/// both consume ONE `TorrentColumnWidths` value (the list view's @State),
/// so the labels cannot drift from the columns they name. Caption-sized
/// secondary text: it reads as chrome, not content. Rendered as the first
/// element of the explicit header band above the List (see
/// `TorrentListView.body`'s composition comment for why the band is a
/// VStack, not a safe-area inset).
///
/// RESIZABLE: each resizable column carries a
/// `ColumnResizeDivider` at its trailing boundary — drag it to resize that
/// column (Name absorbs the remainder; it is the flexible column and gets
/// no handle of its own). The dividers are OVERLAYS on the column frames,
/// not HStack members: the header's column geometry stays byte-identical
/// to the rows' (an HStack member would add spacing gaps the rows do not
/// have and misalign every column). Widths write through the pure clamps
/// (`TorrentColumnWidths.clampStatusWidth`/`clampProgressWidth` — minimums
/// that still fit the default-width cases, a Name floor, and a
/// window-width-derived ceiling) and persist at drag-end via the binding's
/// owner (`TorrentListView.commitColumnWidths`).
///
/// The header shows ONLY the three columns — the speeds and
/// peer/seed counts live in each row's caption line (see `TorrentRowView`),
/// deliberately not extra columns (width rationale: `TorrentListColumns`).
private struct TorrentListHeaderView: View {
    /// The column widths (the list view's @State — the SAME value the rows
    /// render). A binding because the dividers write it mid-drag.
    @Binding var widths: TorrentColumnWidths
    /// Called at drag-END: the owner persists the widths (merge-on-write —
    /// see `TorrentListView.commitColumnWidths`).
    let onCommit: () -> Void

    /// The header band's INNER content width (geo width net of both
    /// horizontal paddings) — the clamp arithmetic's `availableContentWidth`.
    /// Sampled from a background GeometryReader (which does NOT affect
    /// layout — a foreground GeometryReader would be greedy inside the
    /// VStack and squeeze the List). The initial value is the 480 pt
    /// window minWidth's content width (480 − 2×12): a sane ceiling before
    /// the first layout pass lands; real drags happen long after.
    @State private var availableContentWidth: CGFloat = 480
        - 2 * TorrentListColumns.contentHorizontalPadding

    var body: some View {
        HStack(spacing: TorrentListColumns.spacing) {
            // Name: the flexible column — matches the row's flexible name
            // frame exactly (maxWidth .infinity, leading). No divider: Name
            // has no width of its own to resize; dragging Status/Progress
            // resizes it as the remainder.
            Text("Name")
                .frame(maxWidth: .infinity, alignment: .leading)
            // Status: resizable width, leading — matches the row's status
            // cell. The divider sits ON the column's trailing boundary
            // (overlay, offset half a spacing into the gap — the hit area
            // straddles the boundary, the visible hairline marks it).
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
            // Progress: resizable width (bar + % text) — matches the row's
            // progress cell. Its divider resizes the column total; the bar
            // inside stays fixed and the % text takes the remainder
            // (TorrentColumnWidths.progressTextWidth).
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
        // The available-width sampler (see the property doc): a BACKGROUND
        // GeometryReader — layout-neutral, so the header's height stays
        // content-driven inside the VStack.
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

/// The drag handle at a resizable column's trailing boundary: a subtle hairline in an 8 pt hit area (the same width as
/// the inter-column spacing, so the handle fits the gap without overlapping
/// the neighbouring column's text), drag-to-resize with the platform's
/// resize cursor on hover.
///
/// Drag mechanics: the gesture's translation is measured from the width at
/// drag START (`dragStartWidth`, captured on the first onChanged — a
/// DragGesture has no began callback), so the column tracks the cursor 1:1
/// no matter how many clamp-adjusted intermediate values the binding wrote
/// mid-drag. `onResize` receives the RAW candidate width — the clamping is
/// the caller's pure function (`TorrentColumnWidths.clamp*Width`), never
/// here: this view holds no policy. `onCommit` fires once at drag-end so
/// the owner persists exactly one write per drag, not one per frame.
private struct ColumnResizeDivider: View {
    /// The column's width at drag start (read fresh from the parent's state
    /// on every render — the drag-start capture below snapshots it).
    let baseWidth: CGFloat
    /// Receives the RAW candidate width (start width + translation); the
    /// caller clamps and writes.
    let onResize: (CGFloat) -> Void
    /// Fires once at drag-end — the owner persists (see the type doc).
    let onCommit: () -> Void

    /// The width snapshot at drag start; nil between drags. @State (not a
    /// local) because the gesture's closures outlive a single body
    /// evaluation and the mid-drag re-renders must not reset it.
    @State private var dragStartWidth: CGFloat?

    var body: some View {
        // The visible hairline (1 pt, centered) inside the 8×16 hit area.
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
            // Cursor feedback: the platform's horizontal-resize cursor while
            // hovering the hit area (the discoverability half of "resizeable"
            // — a hairline alone reads as decoration).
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

/// One list row: the main line carries the
/// three named columns — the torrent's display NAME, a STATUS cell (a
/// colored LABEL pill — `StatusPill`
/// mapping; the nil-state row keeps the plain em-dash text), and the
/// progress BAR with its progress TEXT
/// readout beside it (the bar is the at-a-glance readout, the number the
/// precise one).
///
/// A secondary CAPTION line under the main line carries the speeds and
/// peer/seed counts ("↓ 1.5 KB/s  ↑ 340.0 KB/s  Peers 12 (3 seeds)") —
/// kept out of the three named columns so
/// the row stays readable at the 480 pt
/// window minWidth (see `TorrentListColumns`' width rationale). All
/// readouts go through the pure `RowPresentation` formatters — the view
/// holds no formatting logic of its own.
///
/// RESIZABLE widths: the Status/Progress cells
/// take their widths from the SAME `TorrentColumnWidths` value the header
/// renders (the list view's @State, threaded here) — the row never reads a
/// width literal of its own, so a drag in the header re-lays-out the rows
/// on the same frame.
struct TorrentRowView: View {
    let row: TorrentRow
    /// The resizable column widths — the SAME value the header renders
    /// (single source of truth; see the type doc). Required, not defaulted:
    /// a row that fell back to fresh defaults would silently disagree with
    /// the header the moment the user resized.
    let columnWidths: TorrentColumnWidths

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            // Main line: the three columns, widths shared with
            // the header (`columnWidths` — one value, see the type doc).
            HStack(spacing: TorrentListColumns.spacing) {
                Text(row.displayName)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Status pill: a small
                // colored Label — the SF Symbol + tint come from the pure
                // `StatusPill` mapping (StatusPill.swift; every state
                // covered), the
                // text stays the house `stateLabel`. The tint colors the
                // WHOLE label; for `.secondary` pills that reproduces the
                // quiet look. The nil-state row (no refresh has
                // observed one yet) keeps the plain em-dash text — an
                // unknown is not a guess (StatusPill.swift's file header).
                // Width/truncation contract: the pill fills the (resizable)
                // status column with tail truncation — the DEFAULT width
                // fits "Downloading" in
                // full (TorrentColumnWidths.swift records the
                // arithmetic); the two long labels
                // still truncate by design and resizing is the escape.
                if let pill = row.statusPill {
                    Label(row.statusText, systemImage: pill.systemImage)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(
                            width: columnWidths.statusWidth,
                            alignment: .leading)
                        .foregroundStyle(pill.tint.color)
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
                    // `TorrentRow.progress` is the engine's 0.0...1.0
                    // fraction — exactly ProgressView(value:)'s domain
                    // (total defaults to 1.0). The bar's width is FIXED
                    // (not resizable): a resize gives the extra space to
                    // the % text — the cell the "100%" wrap symptom lived
                    // in.
                    ProgressView(value: row.progress)
                        .frame(width: TorrentColumnWidths.progressBarWidth)
                    Text(row.progressText)
                        .monospacedDigit()
                        // lineLimit(1): the wrap-never guarantee — at the
                        // minimum legal text budget the percent can TRUNCATE
                        // in a pathological font case, but never wrap the
                        // "%" to a second line.
                        .lineLimit(1)
                        .frame(
                            width: columnWidths.progressTextWidth,
                            alignment: .trailing)
                }
                .frame(
                    width: columnWidths.progressWidth,
                    alignment: .leading)
            }
            // Caption line: speeds + peer/seed counts. Monospaced digits
            // keep the rate columns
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

// MARK: - Status footer

/// The subtle status bar/footer at the bottom of the window: total
/// download/upload speed
/// and the number of active torrents.
///
/// 🔴 GLOBAL STATE — the footer always shows the global state,
/// irrespective of any filters applied to the
/// table. The view is THIN over `LibraryTotals` and receives its values
/// from `viewModel.globalTotals` — the view model's seam that reads `rows`
/// (the FULL library), NEVER `visibleRows` (TorrentListViewModel.swift
/// documents the seam).
/// The display strings (glyph + `RowPresentation.speedText`, pluralized
/// active count) are pure `LibraryTotals` computed properties — the view
/// holds no formatting logic.
///
/// "Subtle" styling: caption typography over
/// secondary foreground (the same chrome reading as the header band),
/// monospaced digits so the rates do not jitter on the 1 s refresh, a
/// Divider above (the same band composition as the header), and the
/// speeds LEFT / active count RIGHT — the standard torrent-client status
/// bar arrangement (Transmission/qBittorrent). The footer shows ALWAYS —
/// an empty library reads the honest zeros ("↓ 0 B/s ↑ 0 B/s, 0 active
/// torrents"), the same honest-zero discipline as the row captions (it is
/// a readout of the global state, not per-row content).
private struct TorrentStatusFooter: View {
    /// The whole-library totals (see the type doc's global-state note —
    /// fed from `viewModel.globalTotals`, never the filtered list).
    let totals: LibraryTotals

    var body: some View {
        HStack(spacing: TorrentListColumns.captionSpacing) {
            Text(totals.downSpeedText)
            Text(totals.upSpeedText)
            // The active count right-aligns against the window's trailing
            // edge; the speeds stay leading (the status-bar arrangement
            // above). minLength keeps the pair from colliding at the 480 pt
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

/// The magnet-link entry sheet: one text field,
/// Add/Cancel.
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

// MARK: - Remove confirmation sheet

/// The remove action's confirmation dialog — the "are you sure" the
/// shared entry point (`beginRemoval`) presents, and the home of the ONE
/// checkbox that gates file deletion for the whole selection.
///
/// Composition with the per-row partition (RemoveSelection's file header
/// section 5): the checkbox SUBORDINATES to the partition, never
/// overrides it — confirming with the box checked still partitions, so
/// complete, stopped, and unobserved rows keep their files. The message
/// is `RemoveSelection.helpDetail` reused VERBATIM (the toolbar tooltip's
/// sentence — the dialog and the tooltip cannot drift in what they
/// promise), the checkbox is `deleteFilesCheckboxLabel` (scoped to
/// "known to be incomplete" — what checking it actually deletes), and a
/// selection containing stopped rows shows `stoppedFilesNote` (the one
/// deletion that can never be performed). The sheet holds NO logic of
/// its own: the confirm button dismisses and calls the owner's
/// `confirmRemoval`, which owns the dispatch.
struct RemoveConfirmationSheet: View {
    /// The rows the confirmation was opened with (the owner re-reads them
    /// against live state at confirm time — see `confirmRemoval`).
    let targets: [TorrentRow]
    /// The checkbox state — a BINDING to the owner's seeded state
    /// (`defaultDeleteFiles` at open time; the sheet never re-derives it).
    @Binding var deleteFiles: Bool
    /// Called on Remove, AFTER the sheet dismisses (the owner dispatches
    /// the confirmed removal).
    let onConfirm: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // The "are you sure" title — the count pluralized, so the
            // dialog names what it is about to remove.
            Text(targets.count == 1
                 ? "Remove 1 torrent?"
                 : "Remove \(targets.count) torrents?")
                .font(.headline)
            // The conditional file handling in full — the toolbar
            // tooltip's own sentence, reused verbatim (one statement of
            // what Remove does to files, two surfaces).
            Text(RemoveSelection.helpDetail)
            // The checkbox: ONE for the whole selection, defaulted by the
            // owner from the derivation (never sticky), scoped by its
            // label to what checking it deletes.
            Toggle(RemoveSelection.deleteFilesCheckboxLabel,
                   isOn: $deleteFiles)
            // The stopped-files honesty note: shown when the selection
            // CONTAINS stopped rows — the dialog says outright that their
            // files cannot be deleted, instead of letting the checkbox
            // imply it.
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