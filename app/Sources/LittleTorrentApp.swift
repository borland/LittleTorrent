import SwiftUI
import Foundation

// App entry.
//
// Launch dispatch: if LT_SELFTEST=<scenario> is set in the environment,
// init runs the named selftest scenario and exits 0/1 (headless
// verification, driven by scripts/run-selftest.sh). Unset -> normal GUI
// path. The GUI path prints NOTHING — do not re-add prints.
//
// The GUI is a SINGLE `Window` scene showing TorrentListContainerView, a
// thin observer of AppSessionHolder.shared — the process-wide owner of
// the engine session + view model. Closing the main window keeps the app
// alive with its downloads running; reopening re-shows the existing
// state. Why a single Window and not a WindowGroup: see the main scene's
// comment.
@main
struct LittleTorrentApp: App {
    // Apple-event registration fires once the app has launched in GUI mode
    // (never on the LT_SELFTEST path — that exits during init). The
    // handler object is a static forwarder (ScriptingAEForwarder),
    // retained for the app's lifetime: the App struct is recreated and
    // NSAppleEventManager does not retain handlers.
    @NSApplicationDelegateAdaptor(ScriptingAppDelegate.self) private var appDelegate

    init() {
        if let scenario = ProcessInfo.processInfo.environment["LT_SELFTEST"] {
            SelfTest.run(scenario: scenario)
        }
    }

    var body: some Scene {
        // A SINGLE `Window` scene, not a WindowGroup: on macOS 27.3
        // SwiftUI creates a NEW scene for every LaunchServices open event
        // no open scene claims, so a WindowGroup main scene spawned a
        // duplicate window on external magnet opens — and the documented
        // `.handlesExternalEvents` claim modifier is provably inert here.
        // A single Window scene absorbs those opens, and the AppKit
        // adaptor's application(_:open:) STILL receives the URL, so the
        // router/delegate/scripting paths are untouched. Accepted
        // tradeoff: the scene is single-instance, so ⌘N multi-window is
        // gone. DO NOT add view-level `.onOpenURL` to this content — that
        // combination starves the AppKit delegate.
        Window("LittleTorrent", id: "main") {
            // `.tint` is a VIEW modifier — SwiftUI has no scene- or
            // app-level accent API — so the brand accent (an
            // appearance-adaptive color set in app/Assets.xcassets, see
            // Theme.swift) is applied to the main scene's content here.
            // The Properties and Settings scenes deliberately keep the
            // system accent; extending is one `.tint` line per scene.
            TorrentListContainerView().tint(Theme.accent)
        }
        // `.defaultSize` on the SCENE is the sanctioned route: a
        // content-level `.frame(width:)` would force a FIXED width and
        // break user resizing, while `.defaultSize` sizes the window only
        // when no saved frame restores over it. See MainSceneDefaults'
        // doc comment below.
        .defaultSize(width: MainSceneDefaults.width,
                     height: MainSceneDefaults.height)
        // A SINGLE window whose content follows the torrent whose
        // properties was last invoked (AppSessionHolder.propertiesTargetID
        // — the list view sets it, then openWindow re-fronts/opens this
        // scene). Why not one window per torrent: the data-driven
        // WindowGroup(id:for:) scene is NOT in this SDK's SwiftUI surface —
        // verified, WindowGroup and Window expose only id:/content:
        // initializers. Closing this window never quits the app (the
        // app-alive semantics live in AppSessionHolder).
        Window("Properties", id: TorrentPropertiesScene.id) {
            TorrentPropertiesWindowView()
        }
        Settings {
            PreferencesView()
        }
    }
}

// MARK: - Main window default size

/// The main window's DEFAULT initial size. Baseline: the app's own
/// persisted window frames show SwiftUI's fallback for the main window's
/// fully flexible content is 900 × 450, so the width is 900 × 1.25 =
/// 1125 and the height passes through untouched (the ask was width only).
/// Consumed by the main scene's `.defaultSize` above.
///
/// Gotcha: AppKit persists the window frame under the scene's autosave
/// key ("NSWindow Frame main") and RESTORES it at launch, OVERRIDING the
/// default size — a machine with a saved frame keeps opening at the saved
/// size. The default applies to fresh launches only: new installs,
/// cleared window state.
enum MainSceneDefaults {
    static let width: CGFloat = 1125
    static let height: CGFloat = 450
}