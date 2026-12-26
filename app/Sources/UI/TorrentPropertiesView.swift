// LittleTorrent — app layer: the Properties sub-window (Properties
// requirement, improvements.md 2026-12-26).
//
// Boundary discipline (2a-Q1(a)): this lives in app/Sources/UI/ and must
// never name a bridge type — only EngineLibtorrent/ touches the bridge. It
// names only the app-session holder, the view model's row type, the frozen
// Engine value types, the properties model (TorrentPropertiesModel.swift),
// and SwiftUI/AppKit platform APIs.
//
// WHAT THIS IS: the requirement's "Properties"/"Info" sub-window — invoked
// from the list's context menu and toolbar for EXACTLY ONE selected torrent
// (the requirement's own wording: "When one torrent is selected"). It shows
// the torrent's name, download location, contents (files/names/sizes/
// per-file progress), and the piece-status grid (green = present, white =
// absent — the two-state collapse is documented in TorrentPropertiesModel
// 's header: the frozen surface's pieceStatus() is a Bool bitmap; libtorrent's
// richer per-piece states never reach it).
//
// THE AVAILABILITY GRID EXISTS — the original requirement dropped it
// through its escape hatch ("If not, drop it") because the frozen surface
// had no per-piece availability data; the 2026-12-26 "Availability grid
// redux" decision (decisions.md) lifted the freeze for exactly this
// feature and `Torrent.pieceAvailability()` is on the protocol now. It
// renders as the SECOND grid, same Canvas/batched-fill pattern and same
// refresh contract as the piece-status grid, with a four-band count-to-
// color ramp instead of two states (AvailabilityCellLevel — the mapping
// is a documented judgment call). The whole-torrent scalar
// TorrentStatus.availability is STILL not displayed (bridge-hardcoded 0.0;
// the honest-population ambiguity is recorded in TorrentPropertiesModel's
// header).
//
// WINDOW MECHANICS (documented decision): a SINGLE `Window` scene whose
// content follows the torrent whose properties was last invoked, tracked
// process-wide by AppSessionHolder.propertiesTargetID. The data-driven
// WindowGroup(id:for:) (one window per torrent) is NOT available in this
// SDK: verified against the macOS 27.2 swiftinterface — WindowGroup and
// Window expose only id:/content: initializers, no data-parameterized one
// (the openWindow(id:value:) action survives but has no receiving scene).
// Consequences, all deliberate:
//  - re-invoking Properties for the SAME torrent re-fronts the open window
//    (openWindow activates an already-open scene);
//  - for ANOTHER torrent it SWITCHES the open window's content (the model
//    is rebuilt per target via `.id(torrentID)`);
//  - closing the window never quits the app (req-1's app-alive semantics
//    live in AppSessionHolder — untouched); the MAIN window keeps req-1's
//    semantics too (its own single Window scene — LittleTorrentApp.swift);
//  - a relaunch-restored window finds propertiesTargetID nil (the target is
//    not persisted) and shows the honest "No torrent selected" state.
//
// PIECE-GRID RENDERING (the scale decision): ONE `Canvas` view, NOT one
// SwiftUI view per piece — piece counts reach tens of thousands (a 100 GB
// torrent at 256 KiB pieces is ~400k cells), and per-cell views would
// instantiate thousands of nodes. The draw batches every cell into TWO
// path fills (one green, one white), so a redraw costs O(cells) rect
// appends + 2 fills, not O(cells) view updates. Cell size is FIXED at
// 8 pt with 1 pt spacing (PieceGridMetrics): ~57 columns at the window's
// minimum width, and the whole grid lives in a bounded-height vertical
// ScrollView (the viewport shows ~20 rows; the rest scrolls). An 8 pt cell
// keeps the grid readable at a glance and the layout math exact; the
// honest ceiling is noted on PieceStatusGridView.draw.
//
// The pure pieces below (PropertiesPresentation, PieceGridMetrics,
// PieceCellColor, PropertiesEnablement) are static/side-effect-free and
// unit-tested in app/Tests/TorrentPropertiesTests.swift — the RowPresentation
// discipline (formatters and layout math live apart from the views).

import SwiftUI

// MARK: - Scene identity

/// The Properties sub-window's scene identity — the string the list view's
/// openWindow(id:) and the app's `Window` scene share (one constant, so the
/// two can never drift).
enum TorrentPropertiesScene {
    static let id = "torrentProperties"
}

// MARK: - Pure presentation

/// Pure text formatters and copy for the Properties window — static,
/// side-effect-free, deterministic (the RowPresentation discipline).
enum PropertiesPresentation {

    // MARK: Copy

    /// Shown when the window is open but no properties has been invoked
    /// yet (the relaunch-restore case — the target is not persisted).
    static let noTargetMessage =
        "No torrent selected. Choose a torrent in the list and invoke "
        + "Properties to show it here."

    /// Shown when the target torrent is not in the session — BOTH honest
    /// causes in one message (removed / never added, or the session has not
    /// loaded it yet); the model keeps polling, so a reappearance heals it.
    static let absentMessage =
        "This torrent is not in the running torrent session — it may have "
        + "been removed, or the session has not loaded it (yet). This "
        + "window keeps checking."

    /// Shown while the first refresh pass has not completed.
    static let loadingMessage = "Loading…"

    /// Shown for a metadata-bearing torrent whose (empty) file list is the
    /// real answer.
    static let noFilesMessage = "This torrent has no files."

    /// Shown for a metadata-bearing torrent whose (empty) piece bitmap is
    /// the real answer.
    static let noPiecesMessage = "This torrent has no pieces."

    /// The Contents section's placeholder when `files()` failed — branched
    /// on `hasMetadata` so "not yet" and "failed" are never conflated.
    static func contentsUnavailable(hasMetadata: Bool) -> String {
        hasMetadata
            ? "File information is unavailable (the query failed)."
            : "Metadata has not been fetched yet — the file list will "
                + "appear here."
    }

    /// The Pieces section's placeholder when `pieceStatus()` failed — same
    /// hasMetadata branch as the Contents placeholder.
    static func piecesUnavailable(hasMetadata: Bool) -> String {
        hasMetadata
            ? "Piece information is unavailable (the query failed)."
            : "Metadata has not been fetched yet — the piece grid will "
                + "appear here."
    }

    /// Shown for a metadata-bearing torrent whose availability query
    /// answered EMPTY — the real "not tracked" answer: libtorrent has no
    /// piece picker then — complete/seeding (the picker is dropped once
    /// every piece is present, torrent.cpp:9486-9500) or seed mode
    /// (torrent.cpp:2125-2134). The user-facing copy below is deliberately
    /// looser ("complete, or it has not started downloading"): it stays
    /// honest for every reachable case — seed-mode torrents fit the second
    /// clause.
    static let availabilityNotTrackedMessage =
        "Piece availability is not being tracked right now — the torrent "
        + "is complete, or it has not started downloading."

    /// The Availability section's placeholder when `pieceAvailability()`
    /// failed — same hasMetadata branch as the Pieces placeholder.
    static func availabilityUnavailable(hasMetadata: Bool) -> String {
        hasMetadata
            ? "Piece availability is unavailable (the query failed)."
            : "Metadata has not been fetched yet — the availability grid "
                + "will appear here."
    }

    /// The legend captions beside the grid's color swatches.
    static let legendDownloaded = "Downloaded"
    static let legendNotDownloaded = "Not downloaded"

    /// The availability grid's legend captions — the four bands of
    /// AvailabilityCellLevel, labeled with the peer counts they mean.
    static let legendUnavailable = "No peers (0)"
    static let legendRare = "Rare (1)"
    static let legendModerate = "Moderate (2–4)"
    static let legendHealthy = "Healthy (5+)"

    /// The Availability section's caption: the rarest / mean / most-common
    /// of the per-piece counts ("availability: rarest 0 · mean 3.2 · most
    /// common 12 peers"). Empty input is unreachable from the view (it
    /// branches to the not-tracked copy first); the guard keeps the
    /// formatter total. en_US_POSIX-pinned decimal, the sizeText/speedText
    /// discipline.
    static func availabilityCaption(availability: [Int]) -> String {
        guard !availability.isEmpty,
              let rarest = availability.min(),
              let mostCommon = availability.max() else { return "" }
        let mean = Double(availability.reduce(0, +)) / Double(availability.count)
        return String(format: "availability: rarest %d · mean %.1f · "
            + "most common %d peers",
                      locale: Locale(identifier: "en_US_POSIX"),
                      arguments: [rarest, mean, mostCommon])
    }

    // MARK: Sizes

    /// Human-readable byte size, BINARY units (1024-based — the
    /// torrent-client convention), labeled B, KB, MB, GB, TB. The size
    /// sibling of `RowPresentation.speedText` (same ladder shape, no "/s"):
    ///  - below 1 KB: whole bytes, no decimal ("0 B", "999 B", "1023 B");
    ///  - at/above 1 KB: one decimal ("1.0 KB", "1.5 MB"), en_US_POSIX so
    ///    the decimal point is pinned ASCII (the speedText/progressText
    ///    discipline);
    ///  - negative input clamps to 0 (defensive — sizes are engine facts
    ///    and are never negative; the clamp keeps the formatter total);
    ///  - the ladder TOPS OUT at TB (like speedText): Int64.max renders
    ///    "8388608.0 TB" rather than inventing larger units.
    static func sizeText(_ bytes: Int64) -> String {
        let value = Double(max(0, bytes))
        if value < 1024.0 {
            return String(format: "%.0f B",
                          locale: Locale(identifier: "en_US_POSIX"),
                          arguments: [value])
        }
        let units = ["KB", "MB", "GB", "TB"]
        var scaled = value / 1024.0
        var unitIndex = 0
        while scaled >= 1024.0 && unitIndex < units.count - 1 {
            scaled /= 1024.0
            unitIndex += 1
        }
        return String(format: "%.1f %@",
                      locale: Locale(identifier: "en_US_POSIX"),
                      arguments: [scaled, units[unitIndex]])
    }

    /// The details' Size line: the total, with the wanted size appended in
    /// parentheses ONLY when it is smaller (the deselected-files case —
    /// otherwise the two numbers are identical and the parenthetical would
    /// be noise).
    static func sizeLine(total: Int64, wanted: Int64) -> String {
        if wanted < total {
            return sizeText(total) + " (" + sizeText(wanted) + " wanted)"
        }
        return sizeText(total)
    }

    /// The Pieces section's caption: present/total counts plus the piece
    /// size. ("Piece size" is the torrent's uniform piece length; the
    /// protocol docs note the LAST piece may be smaller — the caption names
    /// the typical size, the caveat lives in the frozen protocol's docs.)
    static func piecesCaption(present: Int, count: Int, pieceLength: Int) -> String {
        "\(present) of \(count) pieces present · piece size "
            + sizeText(Int64(pieceLength))
    }

    // MARK: Section layout constants (pure numbers — the views apply them)

    /// The Contents list's fixed height (pt) — bounded so the window's
    /// total height stays sane regardless of the file count (the List is
    /// lazy; it scrolls internally).
    static let fileListHeight: CGFloat = 160
    /// The piece grid's viewport height (pt) — bounded; the grid scrolls
    /// internally (PieceStatusGridView).
    static let pieceGridHeight: CGFloat = 180
}

/// The piece grid's layout math — pure, exact, unit-pinned.
///
/// FIXED cell size (8 pt) with 1 pt spacing: the grid's columns follow the
/// viewport width, rows follow the piece count, and every cell's rect is
/// pure index arithmetic — so the Canvas draw and the tests share ONE
/// layout truth (the TorrentListColumns discipline: one source of truth,
/// no duplicated literals).
enum PieceGridMetrics {
    /// One cell's edge length (pt). Fixed so the grid stays readable and
    /// the math exact; ~57 columns at the 480 pt window minimum.
    static let cellSize: CGFloat = 8
    /// The gap between cells (pt) — the plate color shows through it, which
    /// is what makes adjacent literal-white cells legible in light mode.
    static let spacing: CGFloat = 1

    /// The columns that fit `width`: floor((width + spacing) / (cellSize +
    /// spacing)), CLAMPED AT 1 — a degenerate width (0, negative, or
    /// narrower than one cell) still yields a valid 1-column grid rather
    /// than a zero divisor downstream (rowCount/cellRect assume columns > 0).
    static func columns(forWidth width: CGFloat) -> Int {
        guard width >= cellSize + spacing else { return 1 }
        return Int((width + spacing) / (cellSize + spacing))
    }

    /// The rows needed for `pieceCount` cells in `columns` columns — CEIL
    /// division (a partial last row still occupies a row). 0 pieces -> 0
    /// rows (the view branches to the no-pieces copy instead of the grid).
    static func rowCount(pieceCount: Int, columns: Int) -> Int {
        guard pieceCount > 0, columns > 0 else { return 0 }
        return (pieceCount + columns - 1) / columns
    }

    /// The grid's content height for `rows` rows: rows * cellSize +
    /// (rows - 1) * spacing (the gaps BETWEEN rows only). 0 rows -> 0.
    static func contentHeight(rows: Int) -> CGFloat {
        guard rows > 0 else { return 0 }
        return CGFloat(rows) * cellSize + CGFloat(rows - 1) * spacing
    }

    /// The rect of the cell at `index` (row-major: index = row * columns +
    /// column). Requires columns > 0 (guaranteed by `columns(forWidth:)`'s
    /// clamp); the caller never passes an out-of-range index (it iterates
    /// the bitmap).
    static func cellRect(index: Int, columns: Int) -> CGRect {
        precondition(columns > 0, "columns must be positive — see columns(forWidth:)")
        let row = index / columns
        let column = index % columns
        return CGRect(
            x: CGFloat(column) * (cellSize + spacing),
            y: CGFloat(row) * (cellSize + spacing),
            width: cellSize,
            height: cellSize)
    }
}

/// The piece grid's two representable cell states — the COLOR COLLAPSE,
/// pinned.
///
/// The requirement asks for "other colors for other statuses if libtorrent
/// has them". Through the FROZEN boundary it does not: `Torrent.pieceStatus()`
/// returns a Bool presence bitmap (the bridge collapses libtorrent's per-piece
/// vocabulary — piece_picker's block states state_none/requested/writing/
/// finished, and the partial-piece bookkeeping around them — into
/// "fully present locally (downloaded and hash-checked)" vs "absent"; see
/// the bridge's piece-info doc and TorrentPropertiesModel's header).
/// Exactly two colors are therefore representable, and this enum IS that
/// pair — the view maps it to green/white (Color is not Equatable, so the
/// tests pin THIS layer, not the Color mapping).
enum PieceCellColor: Equatable {
    /// The piece is fully present locally — rendered GREEN.
    case downloaded
    /// The piece is not fully present — rendered WHITE (the requirement's
    /// literal "non-downloaded ones should be white").
    case notDownloaded

    /// The collapse: present -> .downloaded, absent -> .notDownloaded.
    static func color(have: Bool) -> PieceCellColor {
        have ? .downloaded : .notDownloaded
    }
}

/// The availability grid's cell levels — the COUNT-to-COLOR mapping,
/// pinned as a PURE VALUE TYPE (the PieceCellColor discipline): the bands
/// are app-layer logic the unit tests pin headlessly, and pinning the Color
/// mapping instead would drag SwiftUI's Color — a UI type — into the test
/// target. (Color IS Equatable — the reason is test layering, not
/// Equatable-ness. The pre-existing PieceCellColor comment above states the
/// same rule with the older, imprecise rationale.)
///
/// THE MAPPING IS A DOCUMENTED JUDGMENT CALL. `Torrent.pieceAvailability()`
/// carries integer COUNTS (peers known to have the piece), unbounded above
/// and swarm-size dependent. A ramp normalized to the swarm's own maximum
/// would look identical for a 2-peer and a 200-peer torrent, hiding the
/// absolute scarcity that matters ("can this torrent even be had?").
/// FIXED bands on the absolute count were chosen instead, mirroring the
/// picker's own scarcity notion (a piece the picker sees zero availability
/// for is never requested from the current peers):
///  - 0     -> .unavailable (RED): no connected peer has the piece — the
///             alarming case the grid exists to show;
///  - 1     -> .rare (ORANGE): a single source; one peer leaving makes the
///             piece unavailable;
///  - 2...4 -> .moderate (YELLOW): usable redundancy;
///  - 5+    -> .healthy (GREEN): comfortable redundancy.
/// Negative input clamps to .unavailable (defensive totality — counts are
/// engine facts and never negative).
enum AvailabilityCellLevel: Equatable {
    case unavailable
    case rare
    case moderate
    case healthy

    /// The banding: count -> level. Total over all Int (negative clamps to
    /// .unavailable).
    static func level(availability count: Int) -> AvailabilityCellLevel {
        switch count {
        case ...0: return .unavailable
        case 1: return .rare
        case 2...4: return .moderate
        default: return .healthy
        }
    }
}

/// The Properties invocation's enablement rule — the requirement's own
/// wording ("When ONE torrent is selected") as a pure function.
///
/// The context menu feeds it the SELECTION-AWARE target rows
/// (TorrentListView.targetRows: the whole visible selection when the
/// right-clicked row is part of it, else that row alone — the standard Mac
/// contract); the toolbar feeds it the VISIBLE selection's rows (actions
/// never address torrents the filter hides). The rule itself: EXACTLY ONE
/// target enables the action — 0 targets (nothing selected) and 2+ (a bulk
/// selection) both disable it, because the window shows ONE torrent.
enum PropertiesEnablement {
    /// The single target id when `targetRows` holds exactly one row; nil
    /// otherwise (the disabled state for both the menu item and the
    /// toolbar button).
    static func targetID(_ targetRows: [TorrentRow]) -> TorrentID? {
        targetRows.count == 1 ? targetRows[0].id : nil
    }
}

// MARK: - Window root

/// The Properties sub-window's root: observes the process-wide holder for
/// the target torrent and renders its content (or the honest empty states).
///
/// Thin by construction — all data behavior lives in TorrentPropertiesModel
/// (and its testable seams); this view only wires the holder's published
/// target to the content and bootstraps the session if needed (the
/// relaunch-restore case: a restored window with no target still needs the
/// session up for a LATER invocation to work — startBootstrapIfNeeded is
/// idempotent, improvement 1).
struct TorrentPropertiesWindowView: View {
    /// The process-wide session state (the properties target lives here —
    /// the window follows the LAST invoked torrent; see the file header's
    /// window-mechanics decision).
    @ObservedObject private var session = AppSessionHolder.shared

    var body: some View {
        Group {
            if let torrentID = session.propertiesTargetID {
                // `.id(torrentID)` rebuilds the content (and its model)
                // when the target switches — the window follows the last
                // invoked torrent instead of keeping a stale one.
                TorrentPropertiesContentView(torrentID: torrentID)
                    .id(torrentID)
            } else {
                Text(PropertiesPresentation.noTargetMessage)
                    .foregroundStyle(.secondary)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 480, minHeight: 400)
        // Bootstrap at most once process-wide (idempotent — the main window
        // already did it in the normal path; this only matters for a
        // restored window on a cold launch).
        .task { await AppSessionHolder.shared.startBootstrapIfNeeded() }
    }
}

// MARK: - Content

/// The Properties content for ONE torrent: builds the model over the
/// holder's engine seam and drives its refresh from a `.task` loop.
///
/// The refresh loop is structured concurrency, not a Timer (the model's
/// header documents why): `.task` cancels automatically when the window
/// closes or `.id(torrentID)` rebuilds the content for a new target — no
/// timer can outlive the window it serves. The cadence matches the list's
/// ~1 s polling (TorrentPropertiesModel.refreshIntervalNanoseconds).
struct TorrentPropertiesContentView: View {
    /// The torrent whose properties this window shows.
    let torrentID: TorrentID

    /// The per-torrent data model — rebuilt per target via the parent's
    /// `.id(torrentID)`.
    @StateObject private var model: TorrentPropertiesModel

    init(torrentID: TorrentID) {
        self.torrentID = torrentID
        _model = StateObject(wrappedValue: TorrentPropertiesModel(
            torrentID: torrentID,
            // The production lookup: the holder's engine seam (frozen
            // protocol only — boundary discipline). nil (session not up,
            // or id unknown) is the model's `.absent` path, which keeps
            // polling and self-heals.
            lookup: { id in await AppSessionHolder.shared.torrent(id: id) }))
    }

    var body: some View {
        ScrollView([.vertical]) {
            VStack(alignment: .leading, spacing: 16) {
                switch model.state {
                case .loading:
                    // ProgressView's StringProtocol label init (the Text
                    // overload does not exist on this SDK — verified by the
                    // build).
                    ProgressView(PropertiesPresentation.loadingMessage)
                        .padding()
                        .frame(maxWidth: .infinity)
                case .absent:
                    Text(PropertiesPresentation.absentMessage)
                        .foregroundStyle(.secondary)
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .available(let snapshot):
                    detailsSection(snapshot.status)
                    contentsSection(snapshot)
                    piecesSection(snapshot)
                    availabilitySection(snapshot)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .task {
            // Refresh immediately, then every ~1 s until the window closes
            // or the target switches (cancellation above). The loop is the
            // window's liveness story — see the model's refresh contract.
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(
                    nanoseconds: TorrentPropertiesModel.refreshIntervalNanoseconds)
            }
        }
    }

    // MARK: Sections

    /// The details block: the requirement's named fields (name, download
    /// location) plus the honest supporting facts (info hash, state,
    /// progress, sizes, peers). Speeds/ETA are deliberately NOT repeated —
    /// the list's caption line already shows them, and the requirement
    /// names only these.
    private func detailsSection(_ status: TorrentStatus) -> some View {
        GroupBox("Torrent") {
            VStack(alignment: .leading, spacing: 6) {
                infoRow("Name", RowPresentation.displayName(status.name),
                        truncates: true)
                infoRow("Info hash", torrentID, truncates: true)
                infoRow("Save location", status.savePath.path,
                        truncates: false)
                infoRow("State", RowPresentation.stateLabel(status.state),
                        truncates: true)
                infoRow("Progress", RowPresentation.progressText(status.progress),
                        truncates: true)
                infoRow("Size",
                        PropertiesPresentation.sizeLine(
                            total: status.totalSize, wanted: status.wantedSize),
                        truncates: true)
                infoRow("Peers",
                        RowPresentation.peerText(
                            seedCount: status.seedCount,
                            peerCount: status.peerCount),
                        truncates: true)
            }
        }
    }

    /// One label/value details row. The value is text-selectable (the path
    /// and hash are things users copy); long values truncate with a tail
    /// ellipsis EXCEPT the save location, which wraps (a truncated path is
    /// a useless path).
    private func infoRow(
        _ label: String, _ value: String, truncates: Bool
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 100, alignment: .leading)
            Text(value)
                .textSelection(.enabled)
                .lineLimit(truncates ? 1 : nil)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The Contents section: the requirement's "contents (files/names/
    /// sizes/etc)" — the file list with per-file progress (the frozen
    /// TorrentFile carries it; "etc" covers showing it). nil files branch
    /// on hasMetadata ("not yet" vs "failed"); an empty list is the real
    /// answer for a metadata-bearing torrent with no files.
    private func contentsSection(_ snapshot: TorrentPropertiesSnapshot) -> some View {
        GroupBox("Contents") {
            if let files = snapshot.files {
                if files.isEmpty {
                    Text(PropertiesPresentation.noFilesMessage)
                        .foregroundStyle(.secondary)
                } else {
                    List(files, id: \.index) { file in
                        HStack(spacing: 8) {
                            // Names carry torrent-relative paths (the
                            // bridge reports libtorrent's layout() verbatim)
                            // — MIDDLE truncation keeps the extension
                            // visible on long paths.
                            Text(file.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 8)
                            Text(RowPresentation.progressText(file.progress))
                                .monospacedDigit()
                                .frame(width: 60, alignment: .trailing)
                            Text(PropertiesPresentation.sizeText(file.size))
                                .monospacedDigit()
                                .frame(width: 90, alignment: .trailing)
                        }
                    }
                    .frame(height: PropertiesPresentation.fileListHeight)
                }
            } else {
                Text(PropertiesPresentation.contentsUnavailable(
                    hasMetadata: snapshot.status.hasMetadata))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The Pieces section: the requirement's piece-status grid (green =
    /// present, white = absent — the two-state collapse is documented on
    /// PieceCellColor). nil pieces branches on hasMetadata like Contents;
    /// an empty bitmap is the real answer for a metadata-bearing torrent
    /// with no pieces.
    private func piecesSection(_ snapshot: TorrentPropertiesSnapshot) -> some View {
        GroupBox("Pieces") {
            if let pieces = snapshot.pieces {
                if pieces.havePieces.isEmpty {
                    Text(PropertiesPresentation.noPiecesMessage)
                        .foregroundStyle(.secondary)
                } else {
                    Text(PropertiesPresentation.piecesCaption(
                        present: pieces.piecesPresent,
                        count: pieces.pieceCount,
                        pieceLength: pieces.pieceLength))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    pieceLegend
                    PieceStatusGridView(havePieces: pieces.havePieces)
                        .frame(height: PropertiesPresentation.pieceGridHeight)
                }
            } else {
                Text(PropertiesPresentation.piecesUnavailable(
                    hasMetadata: snapshot.status.hasMetadata))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The grid's color legend. The white swatch carries a thin gray
    /// border so it stays visible against the light-mode window background
    /// (the grid itself solves this with its plate — see PieceStatusGridView).
    private var pieceLegend: some View {
        HStack(spacing: 16) {
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.green)
                    .frame(width: 8, height: 8)
                Text(PropertiesPresentation.legendDownloaded)
            }
            HStack(spacing: 4) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.white)
                    .overlay(
                        RoundedRectangle(cornerRadius: 1)
                            .strokeBorder(Color.gray.opacity(0.6),
                                          lineWidth: 0.5))
                    .frame(width: 8, height: 8)
                Text(PropertiesPresentation.legendNotDownloaded)
            }
        }
        .font(.caption)
    }

    /// The Availability section: the requirement's SECOND grid — per-piece
    /// swarm availability (availability-grid redux, 2026-12-26), the
    /// four-band count-to-color ramp documented on AvailabilityCellLevel.
    /// nil availability branches on hasMetadata like Pieces; an EMPTY
    /// array is the real "engine is not tracking availability" answer
    /// (no piece picker: complete/seeding, or seed mode — see
    /// availabilityNotTrackedMessage) — never conflated with nil.
    private func availabilitySection(_ snapshot: TorrentPropertiesSnapshot) -> some View {
        GroupBox("Availability") {
            if let availability = snapshot.availability {
                if availability.isEmpty {
                    Text(PropertiesPresentation.availabilityNotTrackedMessage)
                        .foregroundStyle(.secondary)
                } else {
                    Text(PropertiesPresentation.availabilityCaption(
                        availability: availability))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    availabilityLegend
                    AvailabilityGridView(availability: availability)
                        .frame(height: PropertiesPresentation.pieceGridHeight)
                }
            } else {
                Text(PropertiesPresentation.availabilityUnavailable(
                    hasMetadata: snapshot.status.hasMetadata))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The availability grid's legend: the four bands' swatches (the
    /// yellow swatch carries the same thin border the piece legend's white
    /// one uses — pale fills need an edge against the light-mode window
    /// background; the grid cells themselves sit on the plate).
    private var availabilityLegend: some View {
        HStack(spacing: 16) {
            availabilitySwatch(.red, PropertiesPresentation.legendUnavailable)
            availabilitySwatch(.orange, PropertiesPresentation.legendRare)
            availabilitySwatch(.yellow, PropertiesPresentation.legendModerate)
            availabilitySwatch(.green, PropertiesPresentation.legendHealthy)
        }
        .font(.caption)
    }

    /// One legend entry: an 8 pt swatch + its caption. The pale fill
    /// (yellow) gets a thin gray border so it stays visible in light mode
    /// — the same treatment the piece legend's white swatch uses.
    private func availabilitySwatch(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 1)
                .fill(color)
                .overlay {
                    if color == .yellow {
                        RoundedRectangle(cornerRadius: 1)
                            .strokeBorder(Color.gray.opacity(0.6),
                                          lineWidth: 0.5)
                    }
                }
                .frame(width: 8, height: 8)
            Text(label)
        }
    }
}

// MARK: - Piece grid

/// The piece-status grid: ONE Canvas view drawing every cell, inside a
/// bounded vertical ScrollView (the file header's scale decision — piece
/// counts reach tens of thousands; per-cell SwiftUI views would not).
///
/// Layout: columns follow the viewport width (measured by the outer
/// GeometryReader), the content height follows the piece count
/// (PieceGridMetrics — the same pure math the tests pin), and the draw
/// batches all cells into two path fills.
struct PieceStatusGridView: View {
    /// The presence bitmap — one entry per piece, in piece order
    /// (TorrentPieceStatus.havePieces; length == pieceCount by the
    /// protocol's contract).
    let havePieces: [Bool]

    /// The plate behind the cells: literal-white cells need SOMETHING
    /// darker than white between and behind them or the grid vanishes into
    /// the light-mode window background. The 1 pt spacing shows the plate,
    /// which is what makes adjacent white cells legible. Gray at 20% works
    /// against both appearances (light and dark mode) and never competes
    /// with the green/white cells on top.
    static let plateColor = Color.gray.opacity(0.2)

    var body: some View {
        // The outer GeometryReader measures the VIEWPORT (the caller fixes
        // the height via .frame); the columns it yields are captured into
        // the draw closure so the Canvas can never disagree with the frame
        // height computed from the same numbers.
        GeometryReader { proxy in
            let columns = PieceGridMetrics.columns(forWidth: proxy.size.width)
            let rows = PieceGridMetrics.rowCount(
                pieceCount: havePieces.count, columns: columns)
            ScrollView([.vertical]) {
                Canvas { ctx, size in
                    Self.draw(havePieces, columns: columns,
                              canvasSize: size, into: &ctx)
                }
                .frame(height: PieceGridMetrics.contentHeight(rows: rows))
            }
        }
    }

    /// Draws the whole grid: one plate fill + ONE path fill per color (the
    /// batching is the scale story — see the file header).
    ///
    /// Scale ceiling (honest): the draw is O(cells) rect appends + 3 fills
    /// per redraw, and the model refreshes every ~1 s, so a redraw happens
    /// per pass. Hundreds of thousands of cells stay tractable (path
    /// appends are cheap; the fills are batched), but this is a full-grid
    /// redraw, not a viewport-culled one — a deliberately drawn-out
    /// optimization (tracking the scroll offset and drawing only visible
    /// rows) was rejected as not worth the machinery at this app's scale.
    static func draw(
        _ havePieces: [Bool], columns: Int, canvasSize: CGSize,
        into ctx: inout GraphicsContext
    ) {
        let rows = PieceGridMetrics.rowCount(
            pieceCount: havePieces.count, columns: columns)
        let gridHeight = PieceGridMetrics.contentHeight(rows: rows)
        // The plate: the full canvas width, the grid's content height.
        ctx.fill(
            Path(CGRect(x: 0, y: 0, width: canvasSize.width, height: gridHeight)),
            with: .color(plateColor))
        // Batch every cell into its color's path — two fills total.
        var downloaded = Path()
        var notDownloaded = Path()
        for (index, have) in havePieces.enumerated() {
            let rect = PieceGridMetrics.cellRect(index: index, columns: columns)
            if have {
                downloaded.addRect(rect)
            } else {
                notDownloaded.addRect(rect)
            }
        }
        ctx.fill(downloaded, with: .color(.green))
        ctx.fill(notDownloaded, with: .color(.white))
    }
}

// MARK: - Availability grid

/// The piece-AVAILABILITY grid: the same ONE-Canvas / batched-path-fill
/// pattern and bounded-ScrollView viewport as PieceStatusGridView (the
/// file header's scale decision applies identically — piece counts reach
/// tens of thousands), with FOUR color bands instead of two
/// (AvailabilityCellLevel — the count-to-color mapping and its rationale).
///
/// Same layout math (PieceGridMetrics — one layout truth for both grids),
/// same plate, same redraw-per-pass story as the piece grid.
struct AvailabilityGridView: View {
    /// The per-piece availability counts — one entry per piece, in piece
    /// order (Torrent.pieceAvailability(); length == piece count by the
    /// engine's contract when non-empty).
    let availability: [Int]

    /// The plate behind the cells — the SAME gray the piece grid uses (one
    /// visual vocabulary for the two grids; the 1 pt spacing shows it so
    /// adjacent same-color cells stay legible).
    static let plateColor = Color.gray.opacity(0.2)

    var body: some View {
        // The outer GeometryReader measures the VIEWPORT (the caller fixes
        // the height via .frame); the columns it yields are captured into
        // the draw closure — identical wiring to PieceStatusGridView.
        GeometryReader { proxy in
            let columns = PieceGridMetrics.columns(forWidth: proxy.size.width)
            let rows = PieceGridMetrics.rowCount(
                pieceCount: availability.count, columns: columns)
            ScrollView([.vertical]) {
                Canvas { ctx, size in
                    Self.draw(availability, columns: columns,
                              canvasSize: size, into: &ctx)
                }
                .frame(height: PieceGridMetrics.contentHeight(rows: rows))
            }
        }
    }

    /// Draws the whole grid: one plate fill + ONE path fill per band (four
    /// fills total — the batching is the scale story, same as
    /// PieceStatusGridView.draw; the band lookup is AvailabilityCellLevel's
    /// pinned mapping).
    static func draw(
        _ availability: [Int], columns: Int, canvasSize: CGSize,
        into ctx: inout GraphicsContext
    ) {
        let rows = PieceGridMetrics.rowCount(
            pieceCount: availability.count, columns: columns)
        let gridHeight = PieceGridMetrics.contentHeight(rows: rows)
        // The plate: the full canvas width, the grid's content height.
        ctx.fill(
            Path(CGRect(x: 0, y: 0, width: canvasSize.width, height: gridHeight)),
            with: .color(plateColor))
        // Batch every cell into its band's path — four fills total.
        var unavailable = Path()
        var rare = Path()
        var moderate = Path()
        var healthy = Path()
        for (index, count) in availability.enumerated() {
            let rect = PieceGridMetrics.cellRect(index: index, columns: columns)
            switch AvailabilityCellLevel.level(availability: count) {
            case .unavailable: unavailable.addRect(rect)
            case .rare: rare.addRect(rect)
            case .moderate: moderate.addRect(rect)
            case .healthy: healthy.addRect(rect)
            }
        }
        ctx.fill(unavailable, with: .color(.red))
        ctx.fill(rare, with: .color(.orange))
        ctx.fill(moderate, with: .color(.yellow))
        ctx.fill(healthy, with: .color(.green))
    }
}