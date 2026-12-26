import SwiftUI
import Foundation

// App entry (piece 3e wiring).
//
// Launch dispatch (piece 2c, unchanged): if LT_SELFTEST=<scenario> is set in
// the environment, init runs the named selftest scenario and exits 0/1
// (headless verification, driven by scripts/run-selftest.sh). Unset -> normal
// GUI path. The piece 1i smoke-test version print is retired (2c): the GUI
// path prints NOTHING — do not re-add prints.
//
// GUI path (3e, composition moved in improvement 1): a SINGLE `Window`
// scene shows TorrentListContainerView, a thin observer of
// AppSessionHolder.shared — the process-wide owner of the composition
// root's bootstrapped state (engine session + view model). Closing the
// main window keeps the app alive with its downloads running; reopening
// re-shows the existing state. WHY a single Window and not a WindowGroup:
// the duplicate-window-on-external-open fix (decision 2026-12-27) — see
// the main scene's comment.
// See AppSessionHolder.swift / TorrentListView.swift. The Properties
// requirement (2026-12-26) adds a second scene — a single Properties
// sub-window (see the scene's comment and TorrentPropertiesView.swift).
@main
struct LittleTorrentApp: App {
    // Piece 4c: the scripting Apple-event registration trigger. The
    // delegate fires once the app has launched in GUI mode (it never fires
    // on the LT_SELFTEST path — that path exits during init below, and the
    // delegate guards on the environment anyway). The handler object the
    // event manager holds is a static forwarder (ScriptingAEForwarder),
    // retained for the app's lifetime — the App struct is recreated and
    // NSAppleEventManager does not retain handlers. See
    // Scripting/ScriptingRegistration.swift.
    @NSApplicationDelegateAdaptor(ScriptingAppDelegate.self) private var appDelegate

    init() {
        if let scenario = ProcessInfo.processInfo.environment["LT_SELFTEST"] {
            SelfTest.run(scenario: scenario)
        }
    }

    var body: some Scene {
        // Main window — a SINGLE `Window` scene (duplicate-window-on-
        // external-open fix, USER DECISION 2026-12-27). WHY not WindowGroup:
        // on macOS 27.3 SwiftUI creates a NEW scene for every LaunchServices
        // open event no open scene claims, so a WindowGroup main scene
        // spawned a duplicate window on external magnet opens; the
        // documented `.handlesExternalEvents` claim modifier is provably
        // inert here (characterization: 15/15 warm duplicates with any
        // claim variant). A single Window scene absorbs those opens — the
        // AppKit adaptor's application(_:open:) STILL receives the URL
        // (characterization v4e), so the router/delegate/scripting paths
        // are untouched. Accepted tradeoff: the scene is single-instance,
        // so ⌘N multi-window is gone. DO NOT add view-level `.onOpenURL`
        // to this content — that combination starves the AppKit delegate
        // (characterization v4c/v4d).
        Window("LittleTorrent", id: "main") {
            // Minor Aesthetics (improvements.md 2026-12-27): the brand
            // accent — the user's teal/green (#0E8F7B light / #25C7A8
            // dark), defined as an appearance-adaptive color set in
            // app/Assets.xcassets (AccentColor.colorset; exact hex pinned
            // by ThemeTests). APPLICATION POINT (documented decision):
            // `.tint` is a VIEW modifier — SwiftUI has no scene- or
            // app-level accent API — so the accent is applied to the MAIN
            // scene's content here (list, progress bars, selection, the
            // downloading pill via Theme.accent). The Properties and
            // Settings scenes keep the system accent — a deliberate scope
            // limit (recorded residual; extending is one `.tint` line per
            // scene). See Theme.swift.
            TorrentListContainerView().tint(Theme.accent)
        }
        // Default initial size (enhancement, user request 2026-12-27):
        // "Set the default initial window width to about 25% larger than
        // whatever it is." MEASURED baseline 900 pt → ×1.25 → 1125 pt;
        // the height passes the measured default (450) through UNCHANGED —
        // the requirement scopes to WIDTH. `.defaultSize(width:height:)`
        // on the SCENE (macOS 13+, verified in the SDK's SwiftUI
        // swiftinterface) is the sanctioned route: a content-level
        // `.frame(width:)` would force a FIXED width and break user
        // resizing, while `.defaultSize` sizes the window only when no
        // saved frame restores over it — the frame-restoration
        // interaction and the full measurement record live in
        // `MainSceneDefaults`' doc comment below. Pinned by
        // MainSceneDefaultsTests (the constants + the arithmetic against
        // the measured baseline).
        .defaultSize(width: MainSceneDefaults.width,
                     height: MainSceneDefaults.height)
        // Properties sub-window (Properties requirement, 2026-12-26): a
        // SINGLE window whose content follows the torrent whose properties
        // was last invoked (AppSessionHolder.propertiesTargetID — the list
        // view sets it, then openWindow re-fronts/opens this scene). WHY a
        // single Window and not one window per torrent: the data-driven
        // WindowGroup(id:for:) scene is NOT in this SDK's SwiftUI surface —
        // verified against the macOS 27.2 swiftinterface, WindowGroup and
        // Window expose only id:/content: initializers (no data-parameterized
        // one; openWindow(id:value:) survives with no receiving scene). The
        // full window-mechanics decision is documented in
        // TorrentPropertiesView.swift's header. Closing this window never
        // quits the app (req-1's app-alive semantics live in
        // AppSessionHolder — untouched), and the MAIN window keeps its own
        // single-instance scene above (req-1 semantics there unchanged).
        Window("Properties", id: TorrentPropertiesScene.id) {
            TorrentPropertiesWindowView()
        }
        // Piece 5d: the standard Settings scene (⌘,) — the preferences
        // window. It binds to the process-wide single instance
        // (PreferencesHolder.shared), the same one the bootstrap and the
        // GUI add rule use. The LT_SELFTEST dispatch in init() above
        // exits before any scene is built, so this scene never exists on
        // the harness path (byte-identical dispatch — do not touch it).
        Settings {
            PreferencesView()
        }
    }
}

// MARK: - Main window default size (enhancement, 2026-12-27)

/// The main window's DEFAULT initial size — the "25% larger default
/// width" enhancement (user request, 2026-12-27: "Set the default
/// initial window width to about 25% larger than whatever it is").
/// Consumed by the main scene's `.defaultSize` above; pinned by
/// MainSceneDefaultsTests.
///
/// MEASURED BASELINE — the method and the evidence (2026-12-27). Before
/// this change NO `.defaultSize` existed anywhere in app/Sources (grep-
/// verified), and the main content carries only `.frame(minWidth: 480,
/// minHeight: 320)` (TorrentListContainerView) over a fully flexible
/// interior (the Name column is `maxWidth: .infinity`, the List scrolls)
/// — no determinate ideal width for SwiftUI's automatic window sizing to
/// consume. The measurement is therefore the app's OWN persisted window
/// frames — `defaults read com.littorrent.LittleTorrent`: AppKit's frame
/// autosave keys ("NSWindow Frame <name>", the NSWindow
/// `frameAutosaveName`/`setFrameUsingName:` mechanism in NSWindow.h),
/// whose names match the two scene IDs ("main", "torrentProperties")
/// exactly — positive evidence that these keys ARE the scene windows'
/// frames. THREE independent never-resized windows all recorded 900 ×
/// 450: the current "main" key, the stale pre-switch WindowGroup-era key
/// (SwiftUI.WindowGroup<LittleTorrent.TorrentListContainerView>-1-…), and
/// the Properties window's key — whose content has NO toolbar and the
/// same minWidth-only constraint, so 900 × 450 is NOT toolbar-driven and
/// NOT scene-type-driven: it is SwiftUI's fallback for flexible content.
/// Positive control for the mechanism: the Settings window's key records
/// 460 × 175, and PreferencesView carries a fixed `.frame(width: 460)` —
/// the autosave keys track real window sizes, and content with a
/// determinate width wins over the fallback. (What was NOT done: a live
/// launch measurement — TCC blocks UI scripting/screenshots for agents,
/// and a fresh-domain probe app would flash a window on the user's
/// screen to measure a DIFFERENT content configuration than the real
/// one; the persisted-frame evidence above is the real app's own
/// behavior and is stronger.)
///
/// THE ARITHMETIC: 900 × 1.25 = 1125 (exact; the request says "about"
/// 25% — the exact product is used, no rounding latitude needed).
///
/// FRAME-RESTORATION INTERACTION (documented honestly): AppKit persists
/// the window frame under the scene's autosave key and RESTORES it at
/// launch, OVERRIDING the scene's default size. A machine that already
/// has a saved "NSWindow Frame main" (this host: 900 × 450) keeps
/// opening at the saved size until that key is removed; the default
/// applies to fresh launches — new installs, cleared window state. The
/// requirement is the DEFAULT initial width, not resizing existing saved
/// frames, so no saved frame is touched.
///
/// SCOPE: the main window only — "the default initial window width"
/// (singular). The Properties window keeps its measured 900 × 450
/// fallback and Settings keeps its content-fixed 460; neither is touched
/// (noted, not changed).
enum MainSceneDefaults {
    /// Default initial width (pt): the measured baseline 900 × 1.25.
    static let width: CGFloat = 1125
    /// Default initial height (pt): the measured default, UNCHANGED —
    /// the requirement scopes to width, and `.defaultSize(width:height:)`
    /// takes both dimensions, so the height passes the measured value
    /// through untouched.
    static let height: CGFloat = 450
}