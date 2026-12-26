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
// GUI path (3e, composition moved in improvement 1): WindowGroup shows
// TorrentListContainerView, a thin observer of AppSessionHolder.shared —
// the process-wide owner of the composition root's bootstrapped state
// (engine session + view model). Closing the main window keeps the app
// alive with its downloads running; reopening re-shows the existing state.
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
        WindowGroup {
            TorrentListContainerView()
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
        // AppSessionHolder — untouched), and the MAIN window's behavior is
        // unchanged (its WindowGroup scene above is untouched).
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