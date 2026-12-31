// LittleTorrent — app layer: the Properties sub-window — invoked for
// EXACTLY ONE selected torrent. UI code here must never name a bridge
// type.
//
// WINDOW MECHANICS: a single `Window` scene whose content follows the
// last-invoked torrent (AppSessionHolder.propertiesTargetID). The
// data-driven WindowGroup(id:for:) is NOT available in this SDK
// (verified against the macOS 27.2 swiftinterface — Window/WindowGroup
// expose only id:/content: initializers, no data-parameterized one).
// Consequences: re-invoking for the same torrent re-fronts the window;
// for another it SWITCHES the content (the model is rebuilt per target
// via `.id(torrentID)`); closing never quits the app; a relaunch-
// restored window shows "No torrent selected" (the target is not
// persisted).
//
// GRID RENDERING: one `Canvas`, not one SwiftUI view per piece — piece
// counts reach tens of thousands and per-cell views would instantiate
// thousands of nodes. The draw batches cells into path fills (two for
// piece status, four for availability). Cell size is fixed at 8 pt with
// 1 pt spacing (PieceGridMetrics).
//
// The pure pieces below (PropertiesPresentation, PieceGridMetrics,
// PieceCellColor, PropertiesEnablement) are static and unit-tested.

import SwiftUI

// MARK: - Scene identity

/// Shared by the list view's openWindow(id:) and the app's `Window`
/// scene — one constant, so the two cannot drift.
enum TorrentPropertiesScene {
    static let id = "torrentProperties"
}

// MARK: - Pure presentation

enum PropertiesPresentation {

    // MARK: Copy

    /// The relaunch-restore case — the target is not persisted.
    static let noTargetMessage =
        "No torrent selected. Choose a torrent in the list and invoke "
        + "Properties to show it here."

    /// Names BOTH honest causes (removed / never added, or the session
    /// has not loaded it yet); the model keeps polling, so a
    /// reappearance heals it.
    static let absentMessage =
        "This torrent is not in the running torrent session — it may have "
        + "been removed, or the session has not loaded it (yet). This "
        + "window keeps checking."

    static let loadingMessage = "Loading…"

    static let noFilesMessage = "This torrent has no files."

    static let noPiecesMessage = "This torrent has no pieces."

    /// Branched on `hasMetadata` so "not yet" and "failed" are never
    /// conflated.
    static func contentsUnavailable(hasMetadata: Bool) -> String {
        hasMetadata
            ? "File information is unavailable (the query failed)."
            : "Metadata has not been fetched yet — the file list will "
                + "appear here."
    }

    static func piecesUnavailable(hasMetadata: Bool) -> String {
        hasMetadata
            ? "Piece information is unavailable (the query failed)."
            : "Metadata has not been fetched yet — the piece grid will "
                + "appear here."
    }

    /// For an EMPTY availability answer — the real "not tracked" case
    /// (libtorrent has no piece picker when complete/seeding or in seed
    /// mode). The copy is deliberately looser so it stays honest for
    /// every reachable case; seed-mode torrents fit the second clause.
    static let availabilityNotTrackedMessage =
        "Piece availability is not being tracked right now — the torrent "
        + "is complete, or it has not started downloading."

    static func availabilityUnavailable(hasMetadata: Bool) -> String {
        hasMetadata
            ? "Piece availability is unavailable (the query failed)."
            : "Metadata has not been fetched yet — the availability grid "
                + "will appear here."
    }

    static let legendDownloaded = "Downloaded"
    static let legendNotDownloaded = "Not downloaded"

    /// Labeled with the peer counts each band means.
    static let legendUnavailable = "No peers (0)"
    static let legendRare = "Rare (1)"
    static let legendModerate = "Moderate (2–4)"
    static let legendHealthy = "Healthy (5+)"

    /// Rarest / mean / most-common of the per-piece counts. Empty input
    /// is unreachable from the view; the guard keeps the formatter total.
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

    /// Binary (1024-based) units, the size sibling of
    /// `RowPresentation.speedText`. The ladder tops out at TB rather than
    /// inventing larger units. Negative input clamps to 0 (defensive).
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

    /// The wanted size is appended ONLY when smaller (the
    /// deselected-files case); otherwise the parenthetical would be noise.
    static func sizeLine(total: Int64, wanted: Int64) -> String {
        if wanted < total {
            return sizeText(total) + " (" + sizeText(wanted) + " wanted)"
        }
        return sizeText(total)
    }

    /// "Piece size" is the torrent's uniform piece length; the protocol
    /// docs note the LAST piece may be smaller.
    static func piecesCaption(present: Int, count: Int, pieceLength: Int) -> String {
        "\(present) of \(count) pieces present · piece size "
            + sizeText(Int64(pieceLength))
    }

    // MARK: Section layout constants (pure numbers — the views apply them)

    /// Bounded so the window's total height stays sane regardless of the
    /// file count (the List scrolls internally).
    static let fileListHeight: CGFloat = 160
    static let pieceGridHeight: CGFloat = 180
}

/// The piece grid's layout math — the Canvas draw and the tests share
/// ONE layout truth.
enum PieceGridMetrics {
    /// ~57 columns at the 480 pt window minimum.
    static let cellSize: CGFloat = 8
    /// The plate color shows through the gap, which is what makes
    /// adjacent literal-white cells legible in light mode.
    static let spacing: CGFloat = 1

    /// Clamped at 1: a degenerate width still yields a valid 1-column
    /// grid rather than a zero divisor downstream.
    static func columns(forWidth width: CGFloat) -> Int {
        guard width >= cellSize + spacing else { return 1 }
        return Int((width + spacing) / (cellSize + spacing))
    }

    /// CEIL division — a partial last row still occupies a row.
    static func rowCount(pieceCount: Int, columns: Int) -> Int {
        guard pieceCount > 0, columns > 0 else { return 0 }
        return (pieceCount + columns - 1) / columns
    }

    /// Rows * cellSize + (rows - 1) * spacing (the gaps BETWEEN rows only).
    static func contentHeight(rows: Int) -> CGFloat {
        guard rows > 0 else { return 0 }
        return CGFloat(rows) * cellSize + CGFloat(rows - 1) * spacing
    }

    /// Row-major: index = row * columns + column.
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

/// The two representable cell states — libtorrent's richer per-piece
/// states do not reach the app through the frozen boundary:
/// `Torrent.pieceStatus()` is a Bool presence bitmap ("fully present
/// locally" vs "absent"). The view maps this to green/white; tests pin
/// THIS layer, not the Color mapping.
enum PieceCellColor: Equatable {
    case downloaded
    case notDownloaded

    static func color(have: Bool) -> PieceCellColor {
        have ? .downloaded : .notDownloaded
    }
}

/// The count-to-color mapping, pinned as a pure value type so tests do
/// not drag SwiftUI's Color into the test target.
///
/// JUDGMENT CALL: fixed bands on the ABSOLUTE count, not a ramp
/// normalized to the swarm's maximum — a normalized ramp would look
/// identical for a 2-peer and a 200-peer torrent, hiding the absolute
/// scarcity that matters. 0 = no connected peer has the piece (the
/// alarming case the grid exists to show); 1 = a single source; 2...4 =
/// usable redundancy; 5+ = comfortable. Negative clamps to .unavailable.
enum AvailabilityCellLevel: Equatable {
    case unavailable
    case rare
    case moderate
    case healthy

    static func level(availability count: Int) -> AvailabilityCellLevel {
        switch count {
        case ...0: return .unavailable
        case 1: return .rare
        case 2...4: return .moderate
        default: return .healthy
        }
    }
}

/// EXACTLY ONE selected torrent enables the action — the window shows
/// ONE torrent, so 0 and 2+ targets both disable it.
enum PropertiesEnablement {
    /// nil is the disabled state for both the menu item and the toolbar
    /// button.
    static func targetID(_ targetRows: [TorrentRow]) -> TorrentID? {
        targetRows.count == 1 ? targetRows[0].id : nil
    }
}

// MARK: - Window root

/// Thin by construction — all data behavior lives in
/// TorrentPropertiesModel; this view wires the holder's published target
/// to the content.
struct TorrentPropertiesWindowView: View {
    @ObservedObject private var session = AppSessionHolder.shared

    var body: some View {
        Group {
            if let torrentID = session.propertiesTargetID {
                // Rebuilds the content (and its model) when the target
                // switches, instead of keeping a stale one.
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
        // Idempotent; this only matters for a restored window on a cold
        // launch.
        .task { await AppSessionHolder.shared.startBootstrapIfNeeded() }
    }
}

// MARK: - Content

/// The refresh loop is structured concurrency, not a Timer: `.task`
/// cancels automatically when the window closes or `.id(torrentID)`
/// rebuilds the content — no timer can outlive the window it serves.
struct TorrentPropertiesContentView: View {
    let torrentID: TorrentID

    /// Rebuilt per target via the parent's `.id(torrentID)`.
    @StateObject private var model: TorrentPropertiesModel

    init(torrentID: TorrentID) {
        self.torrentID = torrentID
        _model = StateObject(wrappedValue: TorrentPropertiesModel(
            torrentID: torrentID,
            // nil (session not up, or id unknown) is the model's
            // `.absent` path, which keeps polling and self-heals.
            lookup: { id in await AppSessionHolder.shared.torrent(id: id) }))
    }

    var body: some View {
        ScrollView([.vertical]) {
            VStack(alignment: .leading, spacing: 16) {
                switch model.state {
                case .loading:
                    // ProgressView's StringProtocol label init — the Text
                    // overload does not exist on this SDK.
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
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(
                    nanoseconds: TorrentPropertiesModel.refreshIntervalNanoseconds)
            }
        }
    }

    // MARK: Sections

    /// Speeds/ETA are deliberately not repeated — the list's caption
    /// line already shows them.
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

    /// The save location wraps rather than truncates — a truncated path
    /// is a useless path.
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

    private func contentsSection(_ snapshot: TorrentPropertiesSnapshot) -> some View {
        GroupBox("Contents") {
            if let files = snapshot.files {
                if files.isEmpty {
                    Text(PropertiesPresentation.noFilesMessage)
                        .foregroundStyle(.secondary)
                } else {
                    List(files, id: \.index) { file in
                        HStack(spacing: 8) {
                            // Names carry torrent-relative paths; MIDDLE
                            // truncation keeps the extension visible.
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

    /// The white swatch carries a thin gray border so it stays visible
    /// against the light-mode window background.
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

    /// An EMPTY availability array is the real "not tracked" answer —
    /// never conflated with nil.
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

    private var availabilityLegend: some View {
        HStack(spacing: 16) {
            availabilitySwatch(.red, PropertiesPresentation.legendUnavailable)
            availabilitySwatch(.orange, PropertiesPresentation.legendRare)
            availabilitySwatch(.yellow, PropertiesPresentation.legendModerate)
            availabilitySwatch(.green, PropertiesPresentation.legendHealthy)
        }
        .font(.caption)
    }

    /// The pale fill (yellow) gets a thin gray border so it stays
    /// visible in light mode.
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

/// One Canvas drawing every cell, inside a bounded vertical ScrollView
/// (piece counts reach tens of thousands; per-cell SwiftUI views would
/// not).
struct PieceStatusGridView: View {
    /// One entry per piece, in piece order (length == pieceCount by the
    /// protocol's contract).
    let havePieces: [Bool]

    /// Literal-white cells need something darker between and behind them
    /// or the grid vanishes into the light-mode window background. Gray
    /// at 20% works against both appearances.
    static let plateColor = Color.gray.opacity(0.2)

    var body: some View {
        // The GeometryReader measures the VIEWPORT; the columns are
        // captured into the draw closure so the Canvas cannot disagree
        // with the frame height computed from the same numbers.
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

    /// One plate fill + one path fill per color. This is a full-grid
    /// redraw per pass, not viewport-culled — the optimization (tracking
    /// the scroll offset, drawing only visible rows) was rejected as not
    /// worth the machinery at this app's scale.
    static func draw(
        _ havePieces: [Bool], columns: Int, canvasSize: CGSize,
        into ctx: inout GraphicsContext
    ) {
        let rows = PieceGridMetrics.rowCount(
            pieceCount: havePieces.count, columns: columns)
        let gridHeight = PieceGridMetrics.contentHeight(rows: rows)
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

/// The piece-AVAILABILITY grid: the same one-Canvas / batched-fill
/// pattern as PieceStatusGridView, with four color bands instead of two
/// and the same layout math (one layout truth for both grids).
struct AvailabilityGridView: View {
    /// One entry per piece, in piece order (length == piece count when
    /// non-empty, by the engine's contract).
    let availability: [Int]

    /// The same gray the piece grid uses — one visual vocabulary.
    static let plateColor = Color.gray.opacity(0.2)

    var body: some View {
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

    static func draw(
        _ availability: [Int], columns: Int, canvasSize: CGSize,
        into ctx: inout GraphicsContext
    ) {
        let rows = PieceGridMetrics.rowCount(
            pieceCount: availability.count, columns: columns)
        let gridHeight = PieceGridMetrics.contentHeight(rows: rows)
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