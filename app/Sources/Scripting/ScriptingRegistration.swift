// LittleTorrent — app layer: Apple-event registration (piece 4c, step 4).
//
// Why this file exists (breakdown-4 4c): the 4b handler object is an
// NSObject — NSAppleEventManager messages handlers through the ObjC runtime
// and the SwiftUI App struct is not messageable — but it needs a live
// TorrentListViewModel, which only exists after the composition root's
// async bootstrap (TorrentListContainerView.bootstrap). Registration and
// handler availability are therefore two distinct moments:
//
//  1. App launch, GUI path: `ScriptingAppDelegate` — owned through
//     @NSApplicationDelegateAdaptor in LittleTorrentApp — registers the
//     static forwarder below with NSAppleEventManager for every D2 command
//     event id. The LT_SELFTEST dispatch in LittleTorrentApp.init exits the
//     process before launch completes, so registration never fires on the
//     selftest path; the environment guard in applicationDidFinishLaunching
//     makes that explicit rather than relying on the exit timing.
//  2. Bootstrap completion: the composition root installs the real
//     ScriptingEventHandler (bound to the live view model) into the
//     forwarder. Until then the forwarder answers with the suite's own
//     error envelope ('rslt' == "error", 4b's reply shape) — honest, and
//     the same shape 4d's positive control asserts on.
//
// Retention (the spec's hard requirement): NSAppleEventManager does NOT
// retain registered handlers, and the SwiftUI App struct is recreated
// freely — so the object registered with the event manager is the static
// `ScriptingAEForwarder.shared` below, retained for the process lifetime,
// which is the app's lifetime.
//
// Boundary discipline (Q1(a)/D1): app-layer code — may use AppKit/Foundation
// but never names a bridge type (the boundary audit greps Scripting/ for
// them, comments included).

import AppKit
import Foundation

// MARK: - Forwarder (the object NSAppleEventManager holds)

/// The static holder registered with `NSAppleEventManager`: an NSObject
/// whose `@objc` method matches the documented handler contract (A1), so it
/// can stand in for the real `ScriptingEventHandler` from app launch until
/// the composition root installs one.
///
/// Two responsibilities, deliberately split:
///  - `registerWithAppleEventManager()` — called once from the app delegate
///    on the GUI path; registers this forwarder for each of D2's command
///    event ids under the suite's event class (D4). Registration is
///    per-(class, id): the SDK documents no wildcard event id, so each
///    command id is registered explicitly (8 ids, one selector).
///  - `installHandler(_:)` — called by the composition root when the view
///    model exists; from then on events are forwarded to the real handler.
///    Before installation the forwarder replies with the suite's error
///    envelope ("still starting up") when a reply is wanted (A1: a
///    typeNull reply must not be touched — the command's absence of side
///    effects is the honest answer, nothing is fabricated).
///
/// Threading: `installHandler` runs on the main actor (bootstrap is
/// @MainActor); AE delivery runs on the main thread (A4). The one guarded
/// slot follows the same lock-guarded-mailbox discipline as 4b's
/// ScriptingHandlerBox — it is handoff plumbing, not re-entrancy machinery
/// (D3 tolerates re-entrant delivery).
final class ScriptingAEForwarder: NSObject {

    /// The single forwarder, retained for the process lifetime — the
    /// retention mechanism the registration requirement needs (the event
    /// manager does not retain handlers; the App struct is recreated).
    static let shared = ScriptingAEForwarder()

    /// D2's command surface as event ids, under the suite's event class
    /// (D4 — these are the ScriptingAE constants the sdef declares).
    private static let commandEventIDs: [UInt32] = [
        ScriptingAE.list,
        ScriptingAE.count,
        ScriptingAE.addTorrentFile,
        ScriptingAE.addMagnet,
        ScriptingAE.start,
        ScriptingAE.stop,
        ScriptingAE.remove,
        ScriptingAE.removeAndDeleteFiles,
    ]

    private let lock = NSLock()
    private var handler: ScriptingEventHandler?

    /// Registers this forwarder with the shared event manager for every D2
    /// command event id. Idempotent in practice (called once at launch);
    /// re-registering replaces the handler per the SDK's documented
    /// semantics.
    func registerWithAppleEventManager() {
        let manager = NSAppleEventManager.shared()
        for eventID in Self.commandEventIDs {
            manager.setEventHandler(self,
                                    andSelector: #selector(handleAppleEvent(_:withReplyEvent:)),
                                    forEventClass: ScriptingAE.eventClass,
                                    andEventID: eventID)
        }
    }

    /// Hands the real handler (bound to the live view model) over to the
    /// forwarder — called by the composition root once bootstrap completes.
    func installHandler(_ handler: ScriptingEventHandler) {
        lock.lock()
        self.handler = handler
        lock.unlock()
    }

    /// The A1 handler contract — the same method signature the 4b handler
    /// implements; the event manager messages whichever object it holds.
    @objc func handleAppleEvent(_ event: NSAppleEventDescriptor,
                                withReplyEvent replyEvent: NSAppleEventDescriptor) {
        lock.lock()
        let handler = self.handler
        lock.unlock()
        if let handler {
            handler.handleAppleEvent(event, withReplyEvent: replyEvent)
        } else if replyEvent.descriptorType != typeNull {
            // No view model yet (bootstrap still running): answer with the
            // suite's own error envelope rather than fabricating a result.
            ScriptingAECodec.encode(
                .failure("LittleTorrent is still starting up — try again shortly"),
                into: replyEvent)
        }
    }
}

// MARK: - App delegate (GUI-path registration trigger)

/// Owns nothing itself — its single job is to fire registration once the
/// app has launched in GUI mode (piece 4c). Owned by the App struct through
/// @NSApplicationDelegateAdaptor, so its lifetime matches the app's.
///
/// GUI path only: the LT_SELFTEST dispatch in LittleTorrentApp.init exits
/// the process during init (SelfTest.run returns Never), before launch
/// completes — applicationDidFinishLaunching never fires on that path. The
/// environment guard below states the rule explicitly instead of relying on
/// the exit timing, so a future harness change cannot silently turn the
/// selftest path into an AE-registering one.
final class ScriptingAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ProcessInfo.processInfo.environment["LT_SELFTEST"] == nil else {
            return
        }
        ScriptingAEForwarder.shared.registerWithAppleEventManager()
    }
}