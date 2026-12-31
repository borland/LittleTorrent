import SwiftUI
import Foundation

// App entry. If LT_SELFTEST=<scenario> is set, init runs that
// selftest scenario and exits 0/1 (headless verification, driven by
// scripts/run-selftest.sh); otherwise the normal GUI path runs. The GUI
// path prints nothing — do not re-add prints.
//
// AppSessionHolder.shared is the process-wide owner of the engine
// session + view model; closing the main window keeps the app alive
// with its downloads running.
@main
struct LittleTorrentApp: App {
    // Fires only once the app has launched in GUI mode. The handler is
    // retained for the app's lifetime: NSAppleEventManager does not
    // retain handlers, and the App struct is recreated.
    @NSApplicationDelegateAdaptor(ScriptingAppDelegate.self) private var appDelegate

    init() {
        if let scenario = ProcessInfo.processInfo.environment["LT_SELFTEST"] {
            SelfTest.run(scenario: scenario)
        }
    }

    var body: some Scene {
        // A single Window, not a WindowGroup: on macOS 27.3 SwiftUI
        // creates a new scene for every LaunchServices open event no
        // open scene claims, and .handlesExternalEvents is inert here —
        // so a WindowGroup spawned a duplicate window on external magnet
        // opens. The AppKit adaptor's application(_:open:) still
        // receives the URL. Tradeoff: no multi-window. Do NOT add
        // view-level .onOpenURL to this content — it starves the AppKit
        // delegate.
        Window("LittleTorrent", id: "main") {
            // .tint is a view modifier (SwiftUI has no scene- or
            // app-level accent API), so the brand accent is applied to
            // the content here. Properties and Settings deliberately
            // keep the system accent.
            TorrentListContainerView().tint(Theme.accent)
        }
        // Scene-level .defaultSize: a content-level .frame would force
        // a fixed width and break resizing.
        .defaultSize(width: MainSceneDefaults.width,
                     height: MainSceneDefaults.height)
        // Single window following the last-invoked properties target
        // (AppSessionHolder.propertiesTargetID). One window per torrent
        // is not possible: the data-driven WindowGroup(id:for:)
        // initializer is not in this SDK's SwiftUI surface.
        Window("Properties", id: TorrentPropertiesScene.id) {
            TorrentPropertiesWindowView()
        }
        Settings {
            PreferencesView()
        }
    }
}

// MARK: - Main window default size

/// Main window default size: SwiftUI's fallback for this flexible
/// content is 900 × 450, so the width is widened 1.25x and the height
/// passes through.
///
/// Gotcha: AppKit persists and restores the window frame under the
/// scene's autosave key, overriding the default — the default applies
/// to fresh launches only.
enum MainSceneDefaults {
    static let width: CGFloat = 1125
    static let height: CGFloat = 450
}