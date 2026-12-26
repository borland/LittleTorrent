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