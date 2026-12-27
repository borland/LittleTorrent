// LittleTorrent — app layer: dock-icon speed overlay — a
// Transmission-style badge showing the global download/upload speeds when
// they are non-zero, so the app's activity is visible while it runs but
// is not on-screen.
//
// Boundary discipline: app/Sources/UI/ — no bridge, no engine.
// The only data dependency is the view model's EXISTING `globalTotals`
// seam (TorrentListViewModel.swift — rows, never visibleRows).
// NO parallel totals computation exists here: the controller reads
// `viewModel.globalTotals` and nothing else. The badge strings reuse the
// house `RowPresentation.speedText` formatter, so badge text and row text
// can never diverge.
//
// 🔴 MECHANISM — the sanctioned `NSDockTile.contentView`:
//  - Transmission's macOS client draws its dock speeds with a custom
//    NSView assigned to `NSApp.dockTile.contentView` (macosx/Badger.mm +
//    macosx/BadgeView.mm on github.com/transmission/transmission): the
//    view draws the application icon as the base (the contentView REPLACES
//    the system tile rendering, so the view must draw the icon itself)
//    plus badge overlays for the non-zero rates, and calls
//    `-[NSDockTile display]` after each update. Its `badgeLabel` is used
//    for a DIFFERENT thing (the completed-torrent count) — the little
//    system badge only renders ~3-4 characters legibly (the convention
//    every project follows — e.g. "99+", "42%"), which is exactly
//    why a "↓ 1.5 MB/s ↑ 340.0 KB/s" pair cannot honestly live there.
//  - `contentView` / `display` / `size` are PUBLIC AppKit APIs since
//    macOS 10.5 (NSDockTile.h): they are the ONLY dock-tile content APIs;
//    there is no newer badge-image API and no private CoreDockServices
//    contact anywhere in this file. The overlay CAN show both speeds
//    honestly (custom drawing, no character cap), exactly like
//    Transmission.
//  - The contentView route is what the field actually uses: Chromium
//    (chrome/browser/ui/cocoa/dock_icon.mm: contentView + display,
//    progress-ring badge over the app icon), Firefox (widget/cocoa/
//    nsMacDockSupport.mm: MOZDockTileView + MOZProgressDockOverlayView),
//    and current-maintained apps like AirBattery. No breakage reports
//    were found for the Sequoia/Tahoe/Liquid-Glass era, and there is
//    ZERO open-source use of any private dock badge/progress API — the
//    public route is the whole story.
//  - Known caveats honored by this implementation: the contentView
//    REPLACES the tile rendering (the view must draw the app icon
//    itself — DockBadgeView does, from `NSApp.applicationIconImage`, the
//    Transmission/Chromium/Firefox pattern); AppKit never auto-redraws
//    (every update calls `-[NSDockTile display]`); `display()`
//    synchronously rasterizes and ships the bitmap to the Dock process,
//    so updates are THROTTLED by the controller's string-equality dedupe
//    (an unchanged rate never re-rasterizes); NSProgressIndicator inside
//    a tile does not animate (the field's unanimous finding) — hence
//    hand-drawn text, not a progress view.
//  - RISK PROFILE (the honest residual): whether the contentView renders
//    as drawn on a given macOS build is NOT verifiable headlessly — TCC
//    blocks screenshots and UI scripting. The structural proof is the
//    seam (the tests record the exact strings the real tile would set);
//    the rendering is USER EYEBALL. Graceful degradation is total: every
//    real-tile call guards `NSApp?.dockTile` (nil in a context without an
//    application object -> no badge, never a crash), and the app is
//    functionally unaffected if the overlay never renders.
//
// THREE LAYERS (the house pattern — cf. SleepPrevention.swift):
//  1. `DockBadgeText` — the PURE string derivation: (downSpeed, upSpeed)
//     -> badge string or nil (both rates zero -> hidden). One function,
//     table-tested; reuses `RowPresentation.speedText` per segment.
//  2. `DockBadgeTile` — the injectable SEAM: `setBadge(_:)` (nil clears)
//     + `detach()` (quit-side teardown). The production implementation is
//     `DockTileBadgeTile` (the real NSDockTile + a custom `DockBadgeView`);
//     tests inject a recording fake and NEVER touch the real dock.
//  3. `DockBadgeController` — the wiring: subscribes to the view model's
//     EXISTING `rows` publisher (NO new timer — see `start()`'s doc),
//     dedupes tile updates by STRING EQUALITY, and applies the same
//     attach/detach + no-resurrection lifecycle as
//     `SleepPreventionController`. AppSessionHolder retains it for the
//     PROCESS LIFETIME: the badge must show with the window CLOSED and the
//     app not frontmost — that is the whole point.
//
// MAIN-THREAD DISCIPLINE: `NSApp.dockTile` / NSView drawing are main-
// thread APIs. `TorrentListViewModel` is @MainActor (its `rows` merge
// happens on the main actor); the controller is @MainActor; the seam
// protocol and the real tile are @MainActor; the publisher sink hops
// through `Task { @MainActor ... }` (the SleepPreventionController's
// documented @Published-willSet pattern — the sink must not read the model
// synchronously, the hop lands the NEW value).

import AppKit
import Combine
import Foundation

// MARK: - 1. The pure text derivation

/// The PURE badge-string derivation (the house pattern: pure derivation +
/// thin platform wrapper). ONE string source for the whole feature — the
/// controller's dedupe, the hide-on-zero rule, and the tests all pin THIS
/// function's output.
///
/// The glyphs match the house footer/row readouts (`LibraryTotals.
/// downSpeedText` / `TorrentRow.downSpeedText`: "↓ "/"↑ " + the SAME
/// `RowPresentation.speedText` formatter), so the badge can never diverge
/// from the in-window text. The two speeds are LINES (joined by
/// `lineSeparator` — the view draws one line per component; a single-line
/// pair would be unreadable at dock-icon size, the same reason
/// Transmission stacks its badges).
enum DockBadgeText {

    /// The line separator inside a badge string: one line per non-zero
    /// speed ("↓ 1.5 MB/s\n↑ 340.0 KB/s"). The view splits on it; the
    /// tests pin the exact joined string.
    static let lineSeparator = "\n"

    /// The badge string for the two GLOBAL rates, or `nil` = HIDDEN.
    ///
    /// The hide rule: BOTH rates zero -> `nil` (the controller clears the
    /// overlay). One side zero -> only that side's line is omitted —
    /// showing "↓ 0 B/s" alongside a live upload would state a zero as if
    /// it were activity; only the NON-ZERO speeds belong on the badge.
    /// Rates are compared against 0 with `>`: the engine never reports
    /// negative rates (the frozen `TorrentStatus` docs), and
    /// `RowPresentation.speedText` clamps negatives to 0 for display
    /// anyway — a negative (defensive) input is treated as zero, never as
    /// activity.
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

/// The injectable seam the controller drives (the SleepAssertionRunning
/// precedent): the production implementation is `DockTileBadgeTile`
/// below; tests inject a recording fake and never touch the real dock.
///
/// @MainActor: the real implementation touches `NSApp.dockTile` and an
/// NSView — main-thread APIs (see the file header's discipline note).
@MainActor
protocol DockBadgeTile: AnyObject {
    /// Shows `text` over the dock icon, or CLEARS the overlay when nil
    /// (both global rates zero — the hide rule). The
    /// controller calls this ONLY when the string changed (its dedupe);
    /// an implementation may still guard internally.
    func setBadge(_ text: String?)

    /// The quit-side teardown (AppSessionHolder.persistForTermination):
    /// removes the overlay entirely so the system renders the plain dock
    /// tile again. Must never throw (the quit path) and must be safe when
    /// nothing was ever shown.
    func detach()
}

/// The badge's PURE geometry derivation: tile height -> line-box, font,
/// and band sizes (the numbers live HERE, not in `draw`, so the tests can
/// pin them). Tile-relative on purpose: dock tiles run ~64-128 pt and a
/// fixed point size would be unreadable at the small end and oversized at
/// the large end.
///
/// The size headroom is spent: 2x the old size (lineHeightFactor 0.30)
/// would put the two-line band at ~72% of the tile — a full takeover
/// of the icon, not a band — and the longest realistic line
/// ("↓ 999.9 MB/s", ~6.5 em wide in bold system) would need ~0.6x
/// horizontal condensing to stay inside the tile. As set (1.5x the old
/// size), the band stays a ~54% strip and the condensing mild (~0.8x) —
/// legible text without eating the icon.
enum DockBadgeGeometry {

    /// Line-box height as a fraction of the tile height.
    static let lineHeightFactor: CGFloat = 0.225

    /// Line-box floor for pathologically small tiles. Below ~36 pt of
    /// tile (8 / 0.225) this floor (not the factor) sets the size; width
    /// condensing (`textScaleFit`) is what keeps the text inside the tile
    /// there. (The OLD 0.15 factor's floor bit below ~53 pt — which is
    /// why the >= 150% size pin only claims heights above that line.)
    static let lineHeightFloor: CGFloat = 8.0

    /// Font point size as a fraction of the line box — 0.85 lets the
    /// natural text height fill the line box without the lines overlapping.
    static let fontToLineRatio: CGFloat = 0.85

    /// Band padding beyond the stacked line boxes (fraction of one line).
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

    /// Horizontal scale for one line: 1.0 when it fits the tile width,
    /// else the fraction that makes it fit EXACTLY — condense, never
    /// clip (AppKit clips drawing to the view, and the tile edge is a
    /// hard limit; a clipped rate string is unreadable chrome).
    static func textScaleFit(textWidth: CGFloat,
                             tileWidth: CGFloat) -> CGFloat {
        guard textWidth > tileWidth, tileWidth > 0 else { return 1.0 }
        return tileWidth / textWidth
    }
}

/// The overlay view: draws the application icon as the base (the
/// contentView REPLACES the system tile rendering — the Transmission
/// BadgeView precedent), plus the speed lines over the bottom when a
/// badge string is set. Pure AppKit drawing; no state beyond `text`.
@MainActor
final class DockBadgeView: NSView {

    /// The current badge string (DockBadgeText format: one line per
    /// non-zero speed), or nil = icon only. Setting it marks the view for
    /// redraw; the controller's string-equality dedupe means a redraw is
    /// only ever requested on a real change.
    var text: String? {
        didSet {
            guard text != oldValue else { return }
            needsDisplay = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        // Base: the app icon, scaled to the tile (Transmission's BadgeView
        // draws NSApp.applicationIconImage the same way — the tile shows
        // NOTHING of the system icon once a contentView is installed).
        if let icon = NSApp?.applicationIconImage {
            icon.draw(in: bounds,
                      from: .zero,
                      operation: .sourceOver,
                      fraction: 1.0)
        }
        // Overlay: the speed lines over a dark band at the bottom of the
        // tile — every size comes from DockBadgeGeometry (the derivation
        // the tests pin), so draw() holds no magic numbers.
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
            // Lines stack from the BOTTOM of the band up (the download
            // line first — it is the more urgent of the two, matching the
            // footer's down-before-up order).
            let y = band.minY + bandHeight * 0.2
                + lineHeight * CGFloat(lines.count - 1 - index)
            let attributed = NSAttributedString(string: line,
                                                attributes: attributes)
            let size = attributed.size()
            // A line wider than the tile is condensed around the tile's
            // midline (centered stays centered); short lines draw as-is.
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
/// Lifecycle: the view is installed LAZILY on the first non-nil badge —
/// an idle app never touches the dock tile at all (zero visual change
/// when nothing is transferring). On a nil badge (rates hit zero) the
/// view STAYS installed and only its overlay is cleared: the drawn icon
/// is stable across the zero-crossing, where installing/removing the
/// view on every transition would swap the tile's rendering back and
/// forth (flicker + icon-style churn). `detach()` (the quit path) removes
/// the view entirely, restoring the system tile.
///
/// GRACEFUL DEGRADATION (the badge is optional chrome, never
/// load-bearing): every entry point guards
/// `NSApp?.dockTile` — a context without an application object gets no
/// badge and no crash. Nothing here throws; the quit path stays total.
@MainActor
final class DockTileBadgeTile: DockBadgeTile {

    /// The installed overlay view, or nil when the tile was never touched
    /// (lazy install — see the type doc) or after `detach()`.
    private var badgeView: DockBadgeView?

    func setBadge(_ text: String?) {
        guard let tile = NSApp?.dockTile else { return }
        guard let text else {
            // Hide (both rates zero): clear the overlay, keep the view
            // installed (the icon stays drawn — see the type doc).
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
        // track it ("view should be height and width resizable" —
        // NSDockTile.h).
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

/// The dock-badge WIRING: rides the view model's EXISTING refresh path —
/// NO new timer (an ungated new timer would regress the idle-CPU work).
///
/// Event source: the view model's `rows` publisher. `refreshStatuses()`
/// merges by EQUALITY (an unchanged pass emits no objectWillChange), so
/// the subscription fires exactly when the library's observable state
/// changed — including the per-row rates — and never churns on an idle
/// poll. That publisher is driven by the EXISTING ~1 s gated poll, the
/// engine's event wake-ups, and the mutation paths (appendRow/remove/
/// start/stop/pause) — the same web `SleepPreventionController`'s 5 s
/// poll backs off of, minus a timer of its own: the badge adds ZERO
/// scheduled work. The sink hops through `Task { @MainActor ... }` (the
/// documented @Published-willSet pattern: the sink must not read the
/// model synchronously; the hop lands the NEW value). The subscription's
/// immediate initial emission simply schedules one extra evaluation —
/// harmless: the string-equality dedupe makes it a no-op.
///
/// 🔴 GLOBAL-STATE SEAM (the footer's discipline, LibraryTotals.swift):
/// the controller reads `viewModel.globalTotals` — the seam that sums
/// `rows`, the FULL library. NEVER `visibleRows`: a name/status filter
/// that hides every torrent must NOT hide the badge (the transfers are
/// still running — visibility off-screen applies with the window
/// closed AND with filters applied).
///
/// DEDUPE: tile updates are suppressed by STRING EQUALITY — setting the
/// same badge text twice is a no-op at the seam. The initial state is
/// "hidden" (nil), so an idle first evaluation calls the tile ZERO times.
///
/// LIFECYCLE (the SleepPreventionController pattern): `start()` wires the
/// subscription and evaluates synchronously once; `detach()` is the
/// quit-path teardown (AppSessionHolder.persistForTermination) — it
/// cancels the subscription, tears the tile down, and sets the
/// no-resurrection guard: a late in-flight evaluation after detach must
/// NOT touch the dock again. AppSessionHolder retains the controller for
/// the PROCESS LIFETIME (the badge survives the main window closing —
/// the whole point).
///
/// Test path: AppSessionHolder wires this controller ONLY off the test
/// path (the `PreferencesHolder.isTestPath` guard — a hosted XCTest run
/// launches the REAL app, so a test-driven torrent must never mutate the
/// real dock icon; the same F12 discipline as the sleep-restore guard).
/// The controller's logic is unit-tested directly with the recording
/// fake tile instead.
@MainActor
final class DockBadgeController {

    private let viewModel: TorrentListViewModel
    private let tile: any DockBadgeTile

    /// The rows subscription (the EXISTING refresh path — see the type
    /// doc). Cancelled by `detach()`; a detached controller must never be
    /// woken again (the isDetached guard would swallow the evaluation
    /// anyway; the cancel keeps the subscription from outliving the
    /// controller).
    private var rowsCancellable: AnyCancellable?

    /// Set by `detach()`: a later in-flight sink Task (already scheduled
    /// before the cancel) must NOT resurrect the badge after the quit-path
    /// teardown. Reset by `start()`.
    private var isDetached = false

    /// The last string applied to the tile (nil = hidden — the initial
    /// state too). The dedupe's memory: `apply` calls the tile ONLY when
    /// the new string differs. Reset to nil by `start()` (a fresh start
    /// faces a fresh tile — the real tile's view was removed by the
    /// previous detach, if any).
    private var appliedText: String?

    init(viewModel: TorrentListViewModel, tile: any DockBadgeTile) {
        self.viewModel = viewModel
        self.tile = tile
    }

    /// Wires the rows subscription AND evaluates once SYNCHRONOUSLY, so
    /// the badge matches the library at wiring time (AppSessionHolder
    /// wires it after the library restore + the model's first polling
    /// pass can already hold rates — a relaunch mid-transfer shows the
    /// badge immediately, no publisher gap). Idempotent: starting again
    /// replaces the subscription (and resets the dedupe state — a fresh
    /// start faces a tile whose view state this controller no longer
    /// knows).
    func start() {
        isDetached = false
        appliedText = nil
        rowsCancellable?.cancel()
        rowsCancellable = viewModel.$rows
            .sink { [weak self] _ in
                // @Published fires willSet — the sink must NOT read the
                // model synchronously; the Task hop lands after the
                // publisher's set completes, seeing the NEW rows (the
                // SleepPreventionController's documented pattern).
                Task { @MainActor in self?.refresh() }
            }
        refresh()
    }

    /// One evaluation: reads the LIVE `globalTotals` (the GLOBAL seam —
    /// rows, never visibleRows) and applies the deduped badge string.
    /// Public for tests — the house rule (the view model's polling doc):
    /// tests drive the evaluation directly and never assert on timer
    /// timing. The no-resurrection guard is FIRST: an evaluation after
    /// detach must never touch the tile.
    func refresh() {
        guard !isDetached else { return }
        let totals = viewModel.globalTotals
        apply(DockBadgeText.text(
            downloadRate: totals.totalDownloadRate,
            uploadRate: totals.totalUploadRate))
    }

    /// The dedupe's apply half: the tile is called ONLY when the string
    /// changed (string equality — including nil vs nil; the same string
    /// twice is one call).
    private func apply(_ text: String?) {
        guard text != appliedText else { return }
        appliedText = text
        tile.setBadge(text)
    }

    /// The teardown (the quit path — AppSessionHolder.persistForTermination
    /// calls it; the SleepPreventionController.detach precedent): cancels
    /// the subscription, tears the tile down (the system renders the
    /// plain dock icon again), and arms the no-resurrection guard.
    /// Idempotent — the second call is a full no-op (the quit path must
    /// never throw and must never double-teardown).
    func detach() {
        guard !isDetached else { return }
        isDetached = true
        rowsCancellable?.cancel()
        rowsCancellable = nil
        tile.detach()
    }
}