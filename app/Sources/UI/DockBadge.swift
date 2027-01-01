// LittleTorrent — app layer: dock-icon speed overlay showing the global
// download/upload speeds when non-zero. UI code here must never name a
// bridge type. The only data dependency is the view model's `globalTotals`
// seam; badge text reuses `RowPresentation.speedText` so it cannot
// diverge from row text.
//
// Mechanism: `NSApp.dockTile.contentView` (public AppKit since macOS
// 10.5; the only dock-tile content API, used by Transmission/Chromium/
// Firefox). Caveats this code honors:
//  - the contentView REPLACES system tile rendering, so the view must
//    draw the app icon itself (from NSApp.applicationIconImage);
//  - AppKit never auto-redraws: every update calls `-[NSDockTile display]`;
//  - `display()` synchronously rasterizes and ships the bitmap to the
//    Dock process, so updates are throttled by string-equality dedupe;
//  - NSProgressIndicator does not animate inside a tile — hence
//    hand-drawn text.
// Every real-tile call guards `NSApp?.dockTile` (nil without an
// application object -> no badge, never a crash).
//
// Layers: `DockBadgeText` (pure string derivation), `DockBadgeTile`
// (injectable seam; tests never touch the real dock), `DockBadgeController`
// (rides the existing `rows` publisher — no new timer; retained for the
// process lifetime so the badge shows with the window closed).
// Everything is @MainActor; publisher sinks hop through
// `Task { @MainActor ... }` because @Published fires willSet.

import AppKit
import Combine
import Foundation

// MARK: - 1. The pure text derivation

/// The badge-string derivation: one line per non-zero speed (a single-line
/// pair would be unreadable at dock-icon size). Glyphs match the in-window
/// readouts so badge and row text cannot diverge.
enum DockBadgeText {

    static let lineSeparator = "\n"

    /// The badge string, or nil = hidden (both rates zero). One side zero
    /// omits only that side's line — showing "↓ 0 B/s" beside a live
    /// upload would state a zero as activity. Rates compared with `>`:
    /// the engine never reports negatives, and any negative input is
    /// treated as zero.
    static func text(downloadRate: Int, uploadRate: Int) -> String? {
        var lines: [String] = []
        if downloadRate > 0 {
            lines.append("↓ " + RowPresentation.speedText(downloadRate))
        }
        if uploadRate > 0 {
            lines.append("↑ " + RowPresentation.speedText(uploadRate))
        }
        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: lineSeparator)
    }
}

// MARK: - 2. The tile seam

/// The injectable seam the controller drives. Production is
/// `DockTileBadgeTile` below; tests inject a recording fake and never
/// touch the real dock.
@MainActor
protocol DockBadgeTile: AnyObject {
    /// Shows `text` over the dock icon, or clears the overlay when nil.
    func setBadge(_ text: String?)

    /// Quit-side teardown: removes the overlay entirely. Must never throw
    /// and must be safe when nothing was ever shown.
    func detach()
}

/// Geometry derivation: tile height -> line-box, font, and band sizes, so
/// the tests can pin the numbers. Tile-relative on purpose: dock tiles run
/// ~64-128 pt and a fixed point size would not scale.
enum DockBadgeGeometry {

    static let lineHeightFactor: CGFloat = 0.225

    /// Below ~36 pt of tile this floor (not the factor) sets the size;
    /// `textScaleFit` keeps the text inside the tile there.
    static let lineHeightFloor: CGFloat = 8.0

    /// 0.85 lets the natural text height fill the line box without the
    /// lines overlapping.
    static let fontToLineRatio: CGFloat = 0.85

    static let bandPaddingFactor: CGFloat = 0.4

    static func lineHeight(tileHeight: CGFloat) -> CGFloat {
        max(lineHeightFloor, tileHeight * lineHeightFactor)
    }

    static func fontSize(tileHeight: CGFloat) -> CGFloat {
        lineHeight(tileHeight: tileHeight) * fontToLineRatio
    }

    static func bandHeight(tileHeight: CGFloat, lineCount: Int) -> CGFloat {
        let lineHeight = lineHeight(tileHeight: tileHeight)
        return lineHeight * CGFloat(lineCount)
            + lineHeight * bandPaddingFactor
    }

    /// Condense, never clip: AppKit clips drawing to the view and the
    /// tile edge is a hard limit.
    static func textScaleFit(textWidth: CGFloat,
                             tileWidth: CGFloat) -> CGFloat {
        guard textWidth > tileWidth, tileWidth > 0 else { return 1.0 }
        return tileWidth / textWidth
    }
}

/// The overlay view: draws the application icon as the base (the
/// contentView replaces system tile rendering), plus the speed lines at
/// the bottom when a badge string is set.
@MainActor
final class DockBadgeView: NSView {

    /// Nil = icon only. Setting it marks the view for redraw.
    var text: String? {
        didSet {
            guard text != oldValue else { return }
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        // The tile shows nothing of the system icon once a contentView
        // is installed, so the view draws the icon itself.
        if let icon = NSApp?.applicationIconImage {
            icon.draw(in: bounds,
                      from: .zero,
                      operation: .sourceOver,
                      fraction: 1.0)
        }
        guard let text, !text.isEmpty else { return }
        let lines = text.components(separatedBy: DockBadgeText.lineSeparator)
        let lineHeight = DockBadgeGeometry.lineHeight(tileHeight: bounds.height)
        let bandHeight = DockBadgeGeometry.bandHeight(
            tileHeight: bounds.height, lineCount: lines.count)
        let band = NSRect(x: 0, y: 0,
                          width: bounds.width, height: bandHeight)
        NSColor.black.withAlphaComponent(0.65).setFill()
        NSBezierPath(roundedRect: band,
                    xRadius: bandHeight * 0.25,
                    yRadius: bandHeight * 0.25).fill()
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(
                ofSize: DockBadgeGeometry.fontSize(tileHeight: bounds.height)),
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph,
        ]
        let ctx = NSGraphicsContext.current?.cgContext
        for (index, line) in lines.enumerated() {
            // Stack from the bottom up: the download line is the more
            // urgent of the two, matching the footer's order.
            let y = band.minY + bandHeight * 0.2
                + lineHeight * CGFloat(lines.count - 1 - index)
            let attributed = NSAttributedString(string: line,
                                                attributes: attributes)
            let size = attributed.size()
            // Condense around the tile's midline so centered stays
            // centered; short lines draw as-is.
            let scaleX = DockBadgeGeometry.textScaleFit(
                textWidth: size.width, tileWidth: bounds.width)
            if let ctx, scaleX < 1.0 {
                ctx.saveGState()
                ctx.translateBy(x: bounds.midX * (1 - scaleX), y: 0)
                ctx.scaleBy(x: scaleX, y: 1)
            }
            attributed.draw(in: NSRect(
                x: bounds.midX - size.width / 2,
                y: y,
                width: size.width,
                height: lineHeight))
            if let ctx, scaleX < 1.0 {
                ctx.restoreGState()
            }
        }
    }
}

/// The production tile: the real `NSApp.dockTile` wearing a
/// `DockBadgeView`.
///
/// The view is installed lazily on the first non-nil badge — an idle app
/// never touches the dock tile. On a nil badge the view STAYS installed
/// and only its overlay is cleared: installing/removing the view per
/// transition would flicker and churn the icon style. `detach()` removes
/// the view entirely, restoring the system tile.
@MainActor
final class DockTileBadgeTile: DockBadgeTile {

    private var badgeView: DockBadgeView?

    func setBadge(_ text: String?) {
        guard let tile = NSApp?.dockTile else { return }
        guard let text else {
            badgeView?.text = nil
            tile.display()
            return
        }
        let view: DockBadgeView
        if let installed = badgeView {
            view = installed
        } else {
            view = DockBadgeView()
            tile.contentView = view
            badgeView = view
        }
        // The tile's size can change (dock state); the contentView must
        // track it (NSDockTile.h).
        let size = tile.size
        if view.frame.size != size {
            view.frame = NSRect(origin: .zero, size: size)
        }
        view.text = text
        tile.display()
    }

    func detach() {
        guard let tile = NSApp?.dockTile else { return }
        tile.contentView = nil
        badgeView = nil
        tile.display()
    }
}

// MARK: - 3. The process-wide controller

/// The dock-badge wiring: rides the view model's existing refresh path —
/// no new timer (an ungated timer would regress idle CPU work). The
/// `rows` publisher merges by equality, so the subscription fires only
/// when observable state changed and never churns on an idle poll.
///
/// Gated by `showDockOverlay`: while off, the badge is never installed
/// and a shown badge is detached (system tile restored). The
/// preferences subscription makes a Settings flip take effect
/// immediately — no restart.
///
/// Reads `viewModel.globalTotals` (sums the FULL library), never
/// `visibleRows`: a filter that hides every torrent must not hide the
/// badge — the transfers are still running.
///
/// `detach()` is the quit-path teardown: cancels the subscriptions and
/// arms a no-resurrection guard so a late in-flight evaluation cannot
/// touch the dock again. AppSessionHolder retains the controller for the
/// process lifetime (the badge survives the window closing).
///
/// AppSessionHolder wires this ONLY off the test path
/// (`!PreferencesHolder.isTestPath`): a hosted XCTest run launches the
/// real app, so a test-driven torrent must never mutate the real dock
/// icon. Tests use the recording fake tile instead.
@MainActor
final class DockBadgeController {

    private let viewModel: TorrentListViewModel
    private let preferencesModel: PreferencesModel
    private let tile: any DockBadgeTile

    private var rowsCancellable: AnyCancellable?

    /// Re-evaluates on every published preference change, so a
    /// `showDockOverlay` flip applies immediately. Cancelled by
    /// `detach()`.
    private var preferencesCancellable: AnyCancellable?

    /// Set by `detach()`: an in-flight sink Task scheduled before the
    /// cancel must not resurrect the badge. Reset by `start()`.
    private var isDetached = false

    /// The last string applied to the tile — the dedupe's memory. Reset
    /// by `start()` (a fresh start faces a fresh tile).
    private var appliedText: String?

    init(viewModel: TorrentListViewModel,
         preferencesModel: PreferencesModel,
         tile: any DockBadgeTile) {
        self.viewModel = viewModel
        self.preferencesModel = preferencesModel
        self.tile = tile
    }

    /// Wires the subscription and evaluates once synchronously, so the
    /// badge matches the library at wiring time (a relaunch mid-transfer
    /// shows the badge immediately, no publisher gap). Idempotent.
    func start() {
        isDetached = false
        appliedText = nil
        rowsCancellable?.cancel()
        rowsCancellable = viewModel.$rows
            .sink { [weak self] _ in
                // @Published fires willSet — the sink must not read the
                // model synchronously; the Task hop lands the NEW value.
                Task { @MainActor in self?.refresh() }
            }
        preferencesCancellable = preferencesModel.$preferences
            .sink { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
        refresh()
    }

    /// Public for tests: they drive the evaluation directly and never
    /// assert on timer timing. The no-resurrection guard is first.
    func refresh() {
        guard !isDetached else { return }
        guard preferencesModel.preferences.showDockOverlay else {
            hideIfShown()
            return
        }
        let totals = viewModel.globalTotals
        apply(DockBadgeText.text(
            downloadRate: totals.totalDownloadRate,
            uploadRate: totals.totalUploadRate))
    }

    /// Pref off while a badge is shown: detach the tile (system icon
    /// restored). Deduped like `apply` — off-then-off is one detach.
    private func hideIfShown() {
        guard appliedText != nil else { return }
        appliedText = nil
        tile.detach()
    }

    /// The tile is called only when the string changed.
    private func apply(_ text: String?) {
        guard text != appliedText else { return }
        appliedText = text
        tile.setBadge(text)
    }

    /// Quit-path teardown; idempotent (the quit path must never
    /// double-teardown).
    func detach() {
        guard !isDetached else { return }
        isDetached = true
        rowsCancellable?.cancel()
        rowsCancellable = nil
        preferencesCancellable?.cancel()
        preferencesCancellable = nil
        tile.detach()
    }
}