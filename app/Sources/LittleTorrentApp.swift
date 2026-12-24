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
// GUI path (3e): WindowGroup shows TorrentListContainerView, which is the
// composition root — it starts the engine async (never blocking the main
// thread), calls the view model's attach() after the engine is running, and
// then shows the torrent list. See TorrentListView.swift.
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